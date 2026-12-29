"""Offline regression tests. No root, live server or credentials required."""
import contextlib
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
from urllib import request, parse

source = Path(__file__).with_name('install.sh').read_text()

def block(name):
    return compile(source.split("<<'" + name + "'\n", 1)[1].split('\n' + name + '\n', 1)[0], name, 'exec')

class Panel:
    def __init__(self):
        self.writes = []
        self.fail = False

    def open(self, req, timeout):
        assert req.headers['Authorization'] == 'Bearer test-token'
        prefix = 'http://127.0.0.1:20530/test/panel/api/'
        assert req.full_url.startswith(prefix)
        route = req.full_url[len(prefix):]
        if req.data:
            self.writes.append(route)
            data = json.loads(req.data)
            if route == 'inbounds/add':
                self.row = dict(data, id=7)
            elif route == 'clients/add':
                assert data['inboundIds'] == [7]
                if not self.fail:
                    self.row['settings']['clients'].append(data['client'])
            else:
                raise AssertionError(route)
            result = None
        elif route == 'inbounds/list':
            result = [self.row]
        elif route == 'inbounds/get/7':
            result = dict(self.row, settings=json.dumps(self.row['settings']))
        else:
            raise AssertionError(route)
        return io.BytesIO(json.dumps(dict(success=True, obj=result)).encode())

class Clients(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.addCleanup(os.chdir, os.getcwd())
        os.chdir(tmp.name)
        self.panel = Panel()
        self.qr = []
        Path('info.txt').write_text('ssh -N -p 22 -L 127.0.0.1:20530:127.0.0.1:20530 root@203.0.113.1\nОткройте http://127.0.0.1:20530/test/\n')
        Path('token.txt').write_text('apiToken: test-token')
        Path('api.key').write_text('test-token')
        self.invoke('PY','203.0.113.1','example.org','http://127.0.0.1:20530/test/','yes')
        self.clients = self.panel.row['settings']['clients']

    def invoke(self, name, *args):
        def capture(cmd, input, check):
            self.assertEqual(cmd[0], 'qrencode')
            self.qr.append(input.decode())
        with patch.object(sys,'argv',['-',*args]), patch.object(request,'build_opener',return_value=self.panel), \
                patch.object(subprocess,'run',capture), contextlib.redirect_stdout(io.StringIO()) as out:
            try:
                exec(block(name), {})
            except SystemExit as exc:
                if exc.code != 0: raise
        return out.getvalue()

    def test_add_and_show(self):
        self.assertEqual([x['email'] for x in self.clients],['client-1','client-2'])
        for n in (3,4):
            text = self.invoke('MANAGER','add')
            self.assertIn(self.qr[-1]+'\n',text)
            self.assertEqual(text.split("\n",1)[1],self.invoke('MANAGER','show',str(n)))
            link = parse.urlsplit(self.qr[-1])
            self.assertEqual(parse.unquote(link.fragment),f'Клиент {n}')
            self.assertEqual(link.username,self.clients[-1]['id'])
            self.assertEqual(link.query,parse.urlsplit(Path('windows.txt').read_text().strip()).query)
        self.assertEqual(len(set(x['id'] for x in self.clients)),4)
        self.assertEqual(self.panel.writes,['inbounds/add','clients/add','clients/add'])
        self.assertNotIn('vless://',self.invoke('MANAGER','list'))

    def test_legacy(self):
        for c,name in zip(self.clients,('windows','android')):
            c['email']=name
        old=json.dumps(self.clients)
        self.assertIn('Клиент 3', self.invoke('MANAGER','add'))
        self.assertEqual(old,json.dumps(self.clients[:2]))
        self.assertIn(self.clients[0]['id'],self.invoke('MANAGER','show','1'))
        self.assertIn('ssh -t',self.invoke('MANAGER','panel'))
        self.clients.pop()
        self.assertIn('Клиент 4',self.invoke('MANAGER','add'))

    def test_fail_closed(self):
        self.panel.fail=True
        with self.assertRaises(SystemExit):
            self.invoke('MANAGER','add')
        self.clients[0]['enable']=False
        with self.assertRaises(SystemExit):
            self.invoke('MANAGER','show','1')
        self.assertFalse(self.qr)

if __name__ == '__main__':
    unittest.main()
