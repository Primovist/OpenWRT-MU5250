"""Exercise session freshness and association with simulated modem replies."""
import json
from pathlib import Path
import shutil
import subprocess
import unittest

ROOT = Path(__file__).resolve().parents[1]


@unittest.skipUnless(shutil.which('node'), 'node is required for this simulation')
class SessionRefreshTest(unittest.TestCase):
    def run_case(self, baseline, diag_ts, dnn='ctnet', apn='ctnet', at_response='', source='zte_qmi_5g_live', ipv4='10.0.0.1'):
        src = (ROOT / 'rootfs-overlay/usr/sbin/u60-modemd').read_text()
        function = src[src.index('function poll_ambr_live() {'):src.index('\nfunction now_monotonic_ms()')]
        function = function.replace("for (let row in split(at.response || '', '\\n'))", "for (let row of split(at.response || '', '\\n'))")
        values = json.dumps(dict(baseline=baseline, diag_ts=diag_ts, dnn=dnn, apn=apn, at_response=at_response, source=source, ipv4=ipv4))
        js = r'''
const v=VALUES, env={ready:true,generation:'session-1',baseline:v.baseline,apn:v.apn,ipv4:v.ipv4};
let ambr_generation='',ambr_fast_retries=0,last_valid_diag_ts='',invalidated_diag_ts='';
let cached_modem={registered:true},cached_slow={sim_state:'ready',iccid:'',imsi:''};
const QMI_DIAG='diag';
function read_live_5g_env(){return env}
function sh(cmd){return cmd.includes('CGCONTRDP') ? JSON.stringify({response:v.at_response}) : JSON.stringify({ok:true,diag_ts:v.diag_ts,dnn:v.dnn,source:v.source,pdu_session_id:2,qci:6,dl_mbps:100,ul_mbps:50})}
function safe_json(s,f){try{return JSON.parse(s)}catch(e){return f}}
function match(s,r){return s.match(r)} function replace(s,r,v){return s.replace(r,v)}
function split(s,d){return s.split(d)} function trim(s){return s.trim()} function lc(s){return s.toLowerCase()}
function length(s){return s.length} function int(s){return parseInt(s,10)} function index(s,x){return s.indexOf(x)}
function substr(s,a,n){return s.substr(a,n)}
FUNCTION
const ok=poll_ambr_live(); process.stdout.write(JSON.stringify({ok,qci:cached_slow.qci,retries:ambr_fast_retries}));
'''.replace('VALUES', values).replace('FUNCTION', function)
        p = subprocess.run(['node', '-e', js], text=True, capture_output=True, check=True)
        return json.loads(p.stdout)

    def test_new_session_requires_new_record_for_current_apn(self):
        self.assertTrue(self.run_case('0000000000000001', '0000000000000002')['ok'])
        self.assertFalse(self.run_case('0000000000000002', '0000000000000002')['ok'])
        self.assertFalse(self.run_case('', '0000000000000002')['ok'])
        self.assertFalse(self.run_case('0000000000000001', '0000000000000002', dnn='ctiot')['ok'])

    def test_unnamed_record_requires_5g_session_and_address(self):
        line = '+CGCONTRDP: 1,2,"ctnet","10.0.0.1.255.255.255.0",,,,,,,,,,,,,,,2,9'
        args = ('0000000000000001', '0000000000000002')
        self.assertTrue(self.run_case(*args, dnn='', at_response=line)['ok'])
        self.assertFalse(self.run_case(*args, dnn='', at_response=line, source='zte_qmi_lte_live')['ok'])
        self.assertFalse(self.run_case(*args, dnn='', at_response=line, ipv4='0.0.0.0')['ok'])
        self.assertFalse(self.run_case(*args, dnn='', at_response=line, ipv4='10.0.0.2')['ok'])
        self.assertFalse(self.run_case(*args, dnn='', at_response='+CGCONTRDP: 1,2,"ctnet"')['ok'])


if __name__ == '__main__':
    unittest.main()
