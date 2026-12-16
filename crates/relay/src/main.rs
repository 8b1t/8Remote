use std::collections::{HashMap, HashSet, VecDeque};
use std::env;
use std::io::{self, Read, Write};
use std::net::{Shutdown, SocketAddr, TcpListener, TcpStream};
use std::thread;
use std::time::{Duration, Instant};

const ROOM_LENGTH: usize = 22;
const TICKET_LENGTH: usize = 43;
// The longest valid prelude includes the viewer role, both credentials and the newline.
const PRELUDE_LIMIT: usize = b"8REMOTE1 viewer ".len() + ROOM_LENGTH + 1 + TICKET_LENGTH + 1;
const PENDING_TIMEOUT: Duration = Duration::from_secs(120);
const RESPONSE_TIMEOUT: Duration = Duration::from_secs(1);
const ACTIVE_IDLE_TIMEOUT: Duration = Duration::from_secs(60);
const WRITE_STALL_TIMEOUT: Duration = Duration::from_secs(15);
const REGISTERED: &[u8] = b"WAIT\n";
const PAIRED: &[u8] = b"OK\n";
const COPY_BUFFER: usize = 16 * 1024;
const MAX_FORWARD_CHUNKS: usize = 8;
const MAX_SPENT_ROOMS: usize = 1_000_000;

#[cfg(unix)]
mod sys_poll {
    use std::os::fd::AsRawFd;

    #[repr(C)]
    #[derive(Clone, Copy)]
    pub struct PollFd {
        pub fd: i32,
        pub events: i16,
        pub revents: i16,
    }

    #[cfg(target_os = "macos")]
    type Nfds = u32;
    #[cfg(not(target_os = "macos"))]
    type Nfds = usize;

    pub const POLLIN: i16 = 0x0001;
    pub const POLLOUT: i16 = 0x0004;

    extern "C" {
        fn poll(fds: *mut PollFd, nfds: Nfds, timeout: i32) -> i32;
    }

    pub fn push(fds: &mut Vec<PollFd>, socket: &impl AsRawFd, events: i16) {
        fds.push(PollFd {
            fd: socket.as_raw_fd(),
            events,
            revents: 0,
        });
    }

    pub fn wait(fds: &mut [PollFd], timeout_ms: i32) -> i32 {
        unsafe { poll(fds.as_mut_ptr(), fds.len() as Nfds, timeout_ms) }
    }
}

type Room = [u8; ROOM_LENGTH];
type Ticket = [u8; TICKET_LENGTH];

#[derive(PartialEq, Eq, Debug)]
enum Role {
    Host,
    Viewer,
}

fn parse_prelude(line: &[u8]) -> Option<(Role, Room, Ticket)> {
    if line.len() > PRELUDE_LIMIT {
        return None;
    }
    let mut parts = line.strip_suffix(b"\n")?.split(|byte| *byte == b' ');
    if parts.next()? != b"8REMOTE1" {
        return None;
    }
    let role = match parts.next()? {
        b"host" => Role::Host,
        b"viewer" => Role::Viewer,
        _ => return None,
    };
    let room: Room = parts.next()?.try_into().ok()?;
    let ticket: Ticket = parts.next()?.try_into().ok()?;
    // Unpadded Base64URL for 16 and 32 bytes must have zero unused bits in the last digit.
    if parts.next().is_some()
        || !b"AQgw".contains(&room[ROOM_LENGTH - 1])
        || !b"AEIMQUYcgkosw048".contains(&ticket[TICKET_LENGTH - 1])
        || !room
            .iter()
            .chain(&ticket)
            .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_'))
    {
        return None;
    }
    Some((role, room, ticket))
}

fn equal_tickets(left: &Ticket, right: &Ticket) -> bool {
    // Both operands have fixed length. Force the accumulated difference to be
    // observed after every byte so the compiler cannot replace this with memcmp.
    let mut difference = 0;
    for (&left, &right) in left.iter().zip(right) {
        difference = std::hint::black_box(difference | (left ^ right));
    }
    difference == 0
}

struct Endpoint {
    stream: TcpStream,
    deadline: Instant,
    prelude: Vec<u8>,
}

impl Endpoint {
    fn read_prelude(&mut self) -> io::Result<bool> {
        while self.prelude.len() < PRELUDE_LIMIT {
            // Leave all bytes after the newline in the socket for forwarding.
            let mut byte = [0];
            match self.stream.read(&mut byte) {
                Ok(0) => return Err(io::ErrorKind::UnexpectedEof.into()),
                Ok(_) => {
                    self.prelude.push(byte[0]);
                    if byte[0] == b'\n' {
                        return Ok(true);
                    }
                }
                Err(error) if is_retryable(&error) => return Ok(false),
                Err(error) => return Err(error),
            }
        }
        Err(io::ErrorKind::InvalidData.into())
    }
}

struct Waiting {
    stream: TcpStream,
    deadline: Instant,
    ticket: Ticket,
    ack: usize,
}

struct Response {
    stream: TcpStream,
    offset: usize,
    deadline: Instant,
}

impl Response {
    fn pending(&mut self, now: Instant) -> bool {
        now < self.deadline
            && write_progress(&mut self.stream, b"ERR\n", &mut self.offset).is_ok_and(|done| !done)
    }
}

fn write_progress(stream: &mut TcpStream, bytes: &[u8], offset: &mut usize) -> io::Result<bool> {
    if *offset < bytes.len() {
        match stream.write(&bytes[*offset..]) {
            Ok(0) => return Err(io::ErrorKind::WriteZero.into()),
            Ok(written) => *offset += written,
            Err(error) if is_retryable(&error) => {}
            Err(error) => return Err(error),
        }
    }
    Ok(*offset == bytes.len())
}

fn is_retryable(error: &io::Error) -> bool {
    matches!(
        error.kind(),
        io::ErrorKind::WouldBlock | io::ErrorKind::Interrupted
    )
}

struct Pipe {
    bytes: Box<[u8; COPY_BUFFER]>,
    used: usize,
    offset: usize,
    stalled_since: Option<Instant>,
}

impl Pipe {
    fn new() -> Self {
        Self {
            bytes: Box::new([0; COPY_BUFFER]),
            used: 0,
            offset: 0,
            stalled_since: None,
        }
    }

    fn forward(
        &mut self,
        source: &mut TcpStream,
        target: &mut TcpStream,
        now: Instant,
    ) -> io::Result<bool> {
        if self
            .stalled_since
            .is_some_and(|since| timed_out(now, since, WRITE_STALL_TIMEOUT))
        {
            return Err(io::ErrorKind::TimedOut.into());
        }
        let mut any_progress = false;
        for _ in 0..MAX_FORWARD_CHUNKS {
            if self.used == 0 {
                match source.read(self.bytes.as_mut_slice()) {
                    Ok(0) => return Err(io::ErrorKind::UnexpectedEof.into()),
                    Ok(used) => self.used = used,
                    Err(error) if is_retryable(&error) => return Ok(any_progress),
                    Err(error) => return Err(error),
                }
            }
            let previous_offset = self.offset;
            let complete = write_progress(target, &self.bytes[..self.used], &mut self.offset)?;
            let progressed = self.offset != previous_offset;
            if progressed {
                any_progress = true;
            }
            if complete {
                self.used = 0;
                self.offset = 0;
                self.stalled_since = None;
            } else {
                if progressed || self.stalled_since.is_none() {
                    self.stalled_since = Some(now);
                }
                // A blocked sink must not prevent us from observing an empty source EOF.
                let mut probe = [0];
                match source.peek(&mut probe) {
                    Ok(0) => return Err(io::ErrorKind::UnexpectedEof.into()),
                    Ok(_) => {}
                    Err(error) if is_retryable(&error) => {}
                    Err(error) => return Err(error),
                }
                break;
            }
        }
        Ok(any_progress)
    }
}

fn timed_out(now: Instant, since: Instant, timeout: Duration) -> bool {
    now.saturating_duration_since(since) >= timeout
}

struct Pair {
    host: TcpStream,
    viewer: TcpStream,
    registration_ack: usize,
    host_ack: usize,
    viewer_ack: usize,
    ack_deadline: Instant,
    last_progress: Instant,
    host_to_viewer: Pipe,
    viewer_to_host: Pipe,
}

impl Pair {
    fn new(host: Waiting, viewer: TcpStream, now: Instant) -> Self {
        Self {
            host: host.stream,
            viewer,
            registration_ack: host.ack,
            host_ack: 0,
            viewer_ack: 0,
            ack_deadline: now + RESPONSE_TIMEOUT,
            last_progress: now,
            host_to_viewer: Pipe::new(),
            viewer_to_host: Pipe::new(),
        }
    }

    fn advance(&mut self, now: Instant) -> io::Result<()> {
        if self.host_ack < PAIRED.len() || self.viewer_ack < PAIRED.len() {
            if now >= self.ack_deadline {
                return Err(io::ErrorKind::TimedOut.into());
            }
            if !write_progress(&mut self.host, REGISTERED, &mut self.registration_ack)? {
                return Ok(());
            }
            let host_ready = write_progress(&mut self.host, PAIRED, &mut self.host_ack)?;
            let viewer_ready = write_progress(&mut self.viewer, PAIRED, &mut self.viewer_ack)?;
            if !host_ready || !viewer_ready {
                return Ok(());
            }
        }

        if timed_out(now, self.last_progress, ACTIVE_IDLE_TIMEOUT) {
            return Err(io::ErrorKind::TimedOut.into());
        }
        let host_progress = self
            .host_to_viewer
            .forward(&mut self.host, &mut self.viewer, now)?;
        let viewer_progress = self
            .viewer_to_host
            .forward(&mut self.viewer, &mut self.host, now)?;
        if host_progress || viewer_progress {
            self.last_progress = now;
        }
        Ok(())
    }
}

impl Drop for Pair {
    fn drop(&mut self) {
        let _ = self.host.shutdown(Shutdown::Both);
        let _ = self.viewer.shutdown(Shutdown::Both);
    }
}

struct Relay {
    pending: VecDeque<Endpoint>,
    waiting: HashMap<Room, Waiting>,
    spent_rooms: HashSet<Room>,
    spent_tickets: HashSet<Ticket>,
    responses: Vec<Response>,
    pairs: Vec<Pair>,
    max_endpoints: usize,
    max_rooms: usize,
}

impl Relay {
    fn new(max_endpoints: usize, max_rooms: usize) -> Self {
        Self {
            pending: VecDeque::new(),
            waiting: HashMap::new(),
            spent_rooms: HashSet::new(),
            spent_tickets: HashSet::new(),
            responses: Vec::new(),
            pairs: Vec::new(),
            max_endpoints,
            // Each waiting room needs an endpoint for its eventual viewer.
            max_rooms: max_rooms.min(max_endpoints / 2),
        }
    }

    fn reject(&mut self, stream: TcpStream, now: Instant) {
        self.responses.push(Response {
            stream,
            offset: 0,
            deadline: now + RESPONSE_TIMEOUT,
        });
    }

    fn admit(&mut self, endpoint: Endpoint, now: Instant) {
        let Some((role, room, ticket)) = parse_prelude(&endpoint.prelude) else {
            self.reject(endpoint.stream, now);
            return;
        };
        match role {
            Role::Host
                if self.waiting.len() + self.pairs.len() < self.max_rooms
                    && self.spent_rooms.len() < MAX_SPENT_ROOMS
                    && !self.spent_rooms.contains(&room)
                    && !self.spent_tickets.contains(&ticket) =>
            {
                self.spent_rooms.insert(room);
                self.spent_tickets.insert(ticket);
                self.waiting.insert(
                    room,
                    Waiting {
                        stream: endpoint.stream,
                        deadline: endpoint.deadline,
                        ticket,
                        ack: 0,
                    },
                );
            }
            Role::Viewer
                if self
                    .waiting
                    .get(&room)
                    .is_some_and(|waiting| equal_tickets(&waiting.ticket, &ticket)) =>
            {
                let host = self.waiting.remove(&room).expect("room checked above");
                self.pairs.push(Pair::new(host, endpoint.stream, now));
            }
            _ => self.reject(endpoint.stream, now),
        }
    }

    fn update(&mut self, listener: &TcpListener, now: Instant) -> io::Result<()> {
        self.pairs.retain_mut(|pair| pair.advance(now).is_ok());
        self.responses.retain_mut(|response| response.pending(now));
        let mut expired = Vec::new();
        self.waiting.retain(|room, waiting| {
            if now >= waiting.deadline {
                if waiting.ack == 0 || waiting.ack == REGISTERED.len() {
                    expired.push(*room);
                    return true;
                }
                return false;
            }
            if write_progress(&mut waiting.stream, REGISTERED, &mut waiting.ack).is_err() {
                return false;
            }
            // Host must wait for OK before sending channel data.
            let mut byte = [0];
            matches!(waiting.stream.peek(&mut byte), Err(error) if is_retryable(&error))
        });
        for room in expired {
            let waiting = self.waiting.remove(&room).expect("room checked above");
            self.reject(waiting.stream, now);
        }

        for _ in 0..self.pending.len() {
            let mut endpoint = self.pending.pop_front().expect("pending length checked");
            if now >= endpoint.deadline {
                self.reject(endpoint.stream, now);
                continue;
            }
            match endpoint.read_prelude() {
                Ok(false) => self.pending.push_back(endpoint),
                Ok(true) => self.admit(endpoint, now),
                Err(_) => self.reject(endpoint.stream, now),
            }
        }

        let connections =
            self.pairs.len() * 2 + self.waiting.len() + self.pending.len() + self.responses.len();
        for _ in 0..(self.max_endpoints - connections).min(64) {
            match listener.accept() {
                Ok((stream, _)) => {
                    if stream.set_nonblocking(true).is_err() || stream.set_nodelay(true).is_err() {
                        continue;
                    }
                    self.pending.push_back(Endpoint {
                        stream,
                        deadline: now + PENDING_TIMEOUT,
                        prelude: Vec::new(),
                    });
                }
                Err(error) if error.kind() == io::ErrorKind::WouldBlock => break,
                Err(error)
                    if matches!(
                        error.kind(),
                        io::ErrorKind::Interrupted
                            | io::ErrorKind::ConnectionAborted
                            | io::ErrorKind::ConnectionReset
                    ) =>
                {
                    continue;
                }
                Err(error) => return Err(error),
            }
        }
        Ok(())
    }

    fn wait_timeout_ms(&self, now: Instant) -> i32 {
        let mut earliest: Option<Instant> = None;
        let mut consider = |deadline: Instant| {
            earliest = Some(match earliest {
                Some(current) => current.min(deadline),
                None => deadline,
            });
        };
        for endpoint in &self.pending {
            consider(endpoint.deadline);
        }
        for waiting in self.waiting.values() {
            consider(waiting.deadline);
        }
        for response in &self.responses {
            consider(response.deadline);
        }
        for pair in &self.pairs {
            if pair.host_ack < PAIRED.len() || pair.viewer_ack < PAIRED.len() {
                consider(pair.ack_deadline);
            } else {
                consider(pair.last_progress + ACTIVE_IDLE_TIMEOUT);
                if let Some(since) = pair.host_to_viewer.stalled_since {
                    consider(since + WRITE_STALL_TIMEOUT);
                }
                if let Some(since) = pair.viewer_to_host.stalled_since {
                    consider(since + WRITE_STALL_TIMEOUT);
                }
            }
        }
        match earliest {
            None => 500,
            Some(deadline) => {
                let remaining = deadline.saturating_duration_since(now);
                if remaining.is_zero() {
                    0
                } else {
                    remaining.as_millis().clamp(1, 250) as i32
                }
            }
        }
    }

    #[cfg(unix)]
    fn wait(&self, listener: &TcpListener, now: Instant) {
        let mut fds = Vec::with_capacity(
            1 + self.pending.len() + self.waiting.len() + self.responses.len() + self.pairs.len() * 2,
        );
        let connections =
            self.pairs.len() * 2 + self.waiting.len() + self.pending.len() + self.responses.len();
        if connections < self.max_endpoints {
            sys_poll::push(&mut fds, listener, sys_poll::POLLIN);
        }
        for endpoint in &self.pending {
            sys_poll::push(&mut fds, &endpoint.stream, sys_poll::POLLIN);
        }
        for waiting in self.waiting.values() {
            let mut events = sys_poll::POLLIN;
            if waiting.ack < REGISTERED.len() {
                events |= sys_poll::POLLOUT;
            }
            sys_poll::push(&mut fds, &waiting.stream, events);
        }
        for response in &self.responses {
            sys_poll::push(&mut fds, &response.stream, sys_poll::POLLOUT);
        }
        for pair in &self.pairs {
            if pair.host_ack < PAIRED.len() || pair.viewer_ack < PAIRED.len() {
                if pair.registration_ack < REGISTERED.len() || pair.host_ack < PAIRED.len() {
                    sys_poll::push(&mut fds, &pair.host, sys_poll::POLLOUT);
                }
                if pair.viewer_ack < PAIRED.len() {
                    sys_poll::push(&mut fds, &pair.viewer, sys_poll::POLLOUT);
                }
            } else {
                let mut host_events = sys_poll::POLLIN;
                if pair.viewer_to_host.used > 0 {
                    host_events |= sys_poll::POLLOUT;
                }
                let mut viewer_events = sys_poll::POLLIN;
                if pair.host_to_viewer.used > 0 {
                    viewer_events |= sys_poll::POLLOUT;
                }
                sys_poll::push(&mut fds, &pair.host, host_events);
                sys_poll::push(&mut fds, &pair.viewer, viewer_events);
            }
        }
        if fds.is_empty() {
            thread::sleep(Duration::from_millis(2));
            return;
        }
        let timeout_ms = self.wait_timeout_ms(now);
        if sys_poll::wait(&mut fds, timeout_ms) < 0
            && io::Error::last_os_error().kind() != io::ErrorKind::Interrupted
        {
            thread::sleep(Duration::from_millis(2));
        }
    }

    #[cfg(not(unix))]
    fn wait(&self, _listener: &TcpListener, _now: Instant) {
        thread::sleep(Duration::from_millis(2));
    }
}

fn limit(name: &str, default: usize, minimum: usize, maximum: usize) -> io::Result<usize> {
    match env::var(name) {
        Ok(value) => value
            .parse()
            .ok()
            .filter(|value| (minimum..=maximum).contains(value))
            .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, format!("invalid {name}"))),
        Err(env::VarError::NotPresent) => Ok(default),
        Err(_) => Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            format!("invalid {name}"),
        )),
    }
}

fn main() -> io::Result<()> {
    let address = match env::var("EIGHTREMOTE_RELAY_BIND") {
        Ok(value) => value.parse::<SocketAddr>().map_err(|_| {
            io::Error::new(
                io::ErrorKind::InvalidInput,
                "invalid EIGHTREMOTE_RELAY_BIND",
            )
        })?,
        Err(env::VarError::NotPresent) => SocketAddr::from(([127, 0, 0, 1], 48731)),
        Err(_) => {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "invalid EIGHTREMOTE_RELAY_BIND",
            ))
        }
    };
    let mut relay = Relay::new(
        limit("EIGHTREMOTE_RELAY_MAX_ENDPOINTS", 128, 2, 512)?,
        limit("EIGHTREMOTE_RELAY_MAX_ROOMS", 32, 1, 256)?,
    );
    let listener = TcpListener::bind(address)?;
    listener.set_nonblocking(true)?;
    eprintln!("8Remote relay listening on {}", listener.local_addr()?);
    loop {
        let now = Instant::now();
        relay.update(&listener, now)?;
        relay.wait(&listener, Instant::now());
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const ROOM: &str = "AAAAAAAAAAAAAAAAAAAAAA";
    const OTHER_ROOM: &str = "BBBBBBBBBBBBBBBBBBBBBA";
    const TICKET: &str = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA";
    const WRONG_TICKET: &str = "BAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA";

    fn prelude(role: &str, room: &str, ticket: &str) -> String {
        format!("8REMOTE1 {role} {room} {ticket}\n")
    }

    #[test]
    fn parses_only_strict_preludes() {
        assert_eq!(
            parse_prelude(prelude("host", ROOM, TICKET).as_bytes()),
            Some((
                Role::Host,
                Room::try_from(ROOM.as_bytes()).unwrap(),
                Ticket::try_from(TICKET.as_bytes()).unwrap()
            ))
        );
        let room = format!("{}-_w", "Z".repeat(ROOM_LENGTH - 3));
        let ticket = format!("{}-_8", "Z".repeat(TICKET_LENGTH - 3));
        let longest = prelude("viewer", &room, &ticket);
        assert_eq!(longest.len(), PRELUDE_LIMIT);
        assert_eq!(parse_prelude(longest.as_bytes()).unwrap().0, Role::Viewer);

        for line in [
            prelude("guest", ROOM, TICKET),
            prelude("host", "short", TICKET),
            prelude("viewer", ROOM, "not a ticket"),
            prelude("host", ROOM, &format!("{TICKET}\r")),
            prelude("host", ROOM, &format!("{TICKET} extra")),
            prelude("host", &format!("{}B", &ROOM[..ROOM_LENGTH - 1]), TICKET),
            prelude("host", ROOM, &format!("{}B", &TICKET[..TICKET_LENGTH - 1])),
            prelude("host", ROOM, &"A".repeat(512)),
        ] {
            assert!(parse_prelude(line.as_bytes()).is_none());
        }
    }

    #[test]
    fn room_limit_leaves_capacity_for_both_endpoints() {
        assert_eq!(Relay::new(2, 32).max_rooms, 1);
        assert_eq!(Relay::new(5, 32).max_rooms, 2);
        assert_eq!(Relay::new(128, 32).max_rooms, 32);
    }

    #[test]
    fn ticket_comparison_checks_full_length() {
        let ticket = [0; 43];
        assert!(equal_tickets(&ticket, &ticket));
        for i in 0..ticket.len() {
            let mut wrong = ticket;
            wrong[i] = 1;
            assert!(!equal_tickets(&ticket, &wrong));
        }
    }

    #[test]
    fn active_timeouts_expire_at_the_limit() {
        let since = Instant::now();
        for timeout in [ACTIVE_IDLE_TIMEOUT, WRITE_STALL_TIMEOUT] {
            assert!(!timed_out(
                since + timeout - Duration::from_millis(1),
                since,
                timeout
            ));
            assert!(timed_out(since + timeout, since, timeout));
            let new_progress = since + Duration::from_millis(1);
            assert!(!timed_out(since + timeout, new_progress, timeout));
        }
    }

    #[test]
    fn wait_timeout_bounds_deadlines_and_idle() {
        let mut relay = Relay::new(8, 2);
        let now = Instant::now();
        assert_eq!(relay.wait_timeout_ms(now), 500);

        let stream = TcpListener::bind("127.0.0.1:0").unwrap();
        let client = TcpStream::connect(stream.local_addr().unwrap()).unwrap();
        relay.pending.push_back(Endpoint {
            stream: client,
            deadline: now + Duration::from_secs(10),
            prelude: Vec::new(),
        });
        assert_eq!(relay.wait_timeout_ms(now), 250);
        assert_eq!(
            relay.wait_timeout_ms(now + Duration::from_secs(10) - Duration::from_millis(37)),
            37
        );
        assert_eq!(relay.wait_timeout_ms(now + Duration::from_secs(10)), 0);
    }

    struct Harness {
        listener: TcpListener,
        relay: Relay,
    }

    impl Harness {
        fn new() -> Self {
            let listener = TcpListener::bind("127.0.0.1:0").unwrap();
            listener.set_nonblocking(true).unwrap();
            Self {
                listener,
                relay: Relay::new(8, 2),
            }
        }

        fn tick(&mut self) {
            self.relay.update(&self.listener, Instant::now()).unwrap();
        }

        fn connect(&mut self, line: &str) -> TcpStream {
            let mut stream = TcpStream::connect(self.listener.local_addr().unwrap()).unwrap();
            stream
                .set_read_timeout(Some(Duration::from_secs(1)))
                .unwrap();
            stream.write_all(line.as_bytes()).unwrap();
            stream
        }

        fn until(&mut self, mut check: impl FnMut(&Relay) -> bool) {
            let deadline = Instant::now() + Duration::from_secs(2);
            loop {
                self.tick();
                if check(&self.relay) {
                    self.tick();
                    return;
                }
                assert!(Instant::now() < deadline, "relay state timeout");
                thread::sleep(Duration::from_millis(2));
            }
        }

        #[track_caller]
        fn read_exact<const N: usize>(&mut self, stream: &mut TcpStream) -> [u8; N] {
            stream.set_nonblocking(true).unwrap();
            let deadline = Instant::now() + Duration::from_secs(2);
            let mut bytes = [0; N];
            let mut offset = 0;
            while offset < bytes.len() {
                self.tick();
                match stream.read(&mut bytes[offset..]) {
                    Ok(0) => panic!("relay closed after {offset} of {N} expected bytes"),
                    Ok(count) => offset += count,
                    Err(error) if is_retryable(&error) => {
                        assert!(Instant::now() < deadline, "relay read timeout");
                        thread::sleep(Duration::from_millis(2));
                    }
                    Err(error) => panic!("relay read failed: {error}"),
                }
            }
            stream.set_nonblocking(false).unwrap();
            bytes
        }
    }

    #[test]
    #[ignore = "requires permission to bind and connect to loopback TCP"]
    fn loopback_validates_pair_and_forwards_bidirectionally() {
        let mut h = Harness::new();
        let mut early_viewer = h.connect(&prelude("viewer", ROOM, TICKET));
        h.until(|r| r.responses.len() == 1);
        assert_eq!(&h.read_exact(&mut early_viewer), b"ERR\n");

        let mut host = h.connect(&prelude("host", ROOM, TICKET));
        h.until(|r| r.waiting.len() == 1);
        assert_eq!(&h.read_exact::<5>(&mut host), REGISTERED);
        let mut impostor = h.connect(&prelude("viewer", ROOM, WRONG_TICKET));
        h.until(|r| r.responses.len() == 1);
        assert_eq!(&h.read_exact(&mut impostor), b"ERR\n");
        let mut collision = h.connect(&prelude("host", ROOM, WRONG_TICKET));
        h.until(|r| r.responses.len() == 1);
        assert_eq!(&h.read_exact(&mut collision), b"ERR\n");

        let mut viewer = h.connect(&(prelude("viewer", ROOM, TICKET) + "first"));
        h.until(|r| r.pairs.len() == 1);
        assert_eq!(&h.read_exact(&mut host), b"OK\nfirst");
        assert_eq!(&h.read_exact(&mut viewer), b"OK\n");

        host.write_all(b"\xff\x00\n").unwrap();
        assert_eq!(&h.read_exact(&mut viewer), b"\xff\x00\n");

        host.shutdown(Shutdown::Both).unwrap();
        h.until(|r| r.pairs.is_empty());
        assert_eq!(viewer.read(&mut [0]).unwrap(), 0);

        for room in [ROOM, OTHER_ROOM] {
            let mut reused = h.connect(&prelude("host", room, TICKET));
            h.until(|r| r.responses.len() == 1);
            assert_eq!(&h.read_exact(&mut reused), b"ERR\n");
        }
    }

    #[test]
    #[ignore = "requires permission to bind and connect to loopback TCP"]
    fn loopback_expires_pending_and_drops_disconnected_hosts() {
        let mut h = Harness::new();
        let mut host = h.connect(&prelude("host", ROOM, TICKET));
        h.until(|r| r.waiting.len() == 1);
        assert_eq!(&h.read_exact::<5>(&mut host), REGISTERED);
        h.relay
            .update(&h.listener, Instant::now() + PENDING_TIMEOUT)
            .unwrap();
        h.until(|r| r.waiting.is_empty() && r.responses.is_empty());
        assert_eq!(&h.read_exact(&mut host), b"ERR\n");

        let host = h.connect(&prelude("host", OTHER_ROOM, WRONG_TICKET));
        h.until(|r| r.waiting.len() == 1);
        host.shutdown(Shutdown::Both).unwrap();
        h.until(|r| r.waiting.is_empty());
    }
}
