import json
import subprocess
from tempfile import TemporaryDirectory
from types import SimpleNamespace
from unittest.mock import patch
import runpy
from pathlib import Path
import unittest

module = runpy.run_path(str(Path(__file__).with_name('measure-host-network.py')))
parse = module['parse_rows']
HEADER = ',interface,state,bytes_in,bytes_out,rx_dupe,rx_ooo,re-tx,rtt_avg,\n'
FLOW = 'tcp4 192.168.1.2:48732<->192.168.1.3:6000,en0,Established,1,200,0,2,3,12.50 ms,\n'


class ScopedNetwork(unittest.TestCase):
    def test_scoped_exact_row(self):
        row = parse(HEADER + 'Other.123,,,999999,,,,,,\n' + FLOW,
                    '192.168.1.2:48732', '192.168.1.3:6000', 'en0')
        self.assertEqual(row['re-tx'], 3)
        self.assertEqual(row['rttAverageMs'], 12.5)
        self.assertNotIn('address', row)

    def test_mismatch_and_closed_not_accepted(self):
        for text in [HEADER + FLOW.replace(':6000', ':6001'), HEADER + FLOW.replace('Established', 'Closed')]:
            self.assertIsNone(parse(text, '192.168.1.2:48732', '192.168.1.3:6000', 'en0'))

    def test_observed_ipv6_dot_port(self):
        local = module['endpoint']('fd00:0:0:1::2', 50021)
        remote = module['endpoint']('fd00:0:0:1::3', 49809)
        text = HEADER + f'tcp6 {local}<->{remote},en0,Established,1200,64000,2,1,7,8.44 ms,\n'
        self.assertEqual(parse(text, local, remote, 'en0')['rttAverageMs'], 8.44)

    def test_arguments_validate_before_process(self):
        for change in [{'pid': 0}, {'seconds': 601}, {'interval': 0}, {'interface': 'en0,global'},
                       {'local_port': 0}, {'remote_address': 'not-an-address'}]:
            with TemporaryDirectory() as temporary:
                values = dict(pid=123, seconds=3, interval=1, interface='en0',
                              local_address='192.168.1.2', local_port=48732,
                              remote_address='192.168.1.3', remote_port=6000, output=Path(temporary)/'data.json')
                values.update(change)
                with patch.object(module['subprocess'], 'run') as run:
                    with self.assertRaises(ValueError):
                        module['collect'](SimpleNamespace(**values))
                    run.assert_not_called()

    def test_command_failure_does_not_claim_complete(self):
        with TemporaryDirectory() as temporary:
            args = SimpleNamespace(pid=123, seconds=3, interval=1, interface='en0',
                                   local_address='192.168.1.2', local_port=48732,
                                   remote_address='192.168.1.3', remote_port=6000,
                                   output=Path(temporary)/'data.json')
            with patch.object(module['subprocess'], 'run', side_effect=subprocess.TimeoutExpired(['nettop'], 4)):
                with self.assertRaises(subprocess.TimeoutExpired):
                    module['collect'](args)
            self.assertFalse(args.output.exists())

    def test_bad_counter_interface_and_duplicate(self):
        for text in [HEADER + FLOW.replace(',200,', ',NaN,'), HEADER + FLOW.replace('en0', 'utun9'),
                     HEADER + FLOW + FLOW, FLOW, HEADER + FLOW.rstrip() + ',extra']:
            with self.assertRaises(ValueError):
                parse(text, '192.168.1.2:48732', '192.168.1.3:6000', 'en0')


if __name__ == '__main__':
    unittest.main()
