#!/usr/bin/env bash
# happ-vps managed CLI v1
# Fresh Ubuntu Server 22.04/24.04 only. Run from an interactive SSH terminal.
set -Eeuo pipefail
export LC_ALL=C PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
unset XUI_ALLOW_UNVERIFIED_UPDATE
[[ $EUID == 0 ]] || { echo "Запустите от root."; exit 1; }
exec 9>/run/happ-vps.lock
flock -n 9 || { echo "Установка уже идёт."; exit 1; }
SELF=$(readlink -f "$0")
D=/root/happ-vps
version=v3.13.0
fail(){ echo "Стоп. $*" >&2; exit 1; }
[[ -t 1 && -r /dev/tty ]] || fail "Нужен терминал SSH."
show(){
  for i in 1 2; do
    file=windows.txt
    if [[ $i == 2 ]]; then file=android.txt; fi
    link=$(cut -d '#' -f1 "$D/$file")
    link="$link#%D0%9A%D0%BB%D0%B8%D0%B5%D0%BD%D1%82%20$i"
    printf 'Клиент %s\n%s\n' "$i" "$link"
    printf '%s' "$link" | qrencode -t UTF8 -m 4 || echo "Используйте ссылку выше."
  done
  echo "Команды: happ-vps help. Раздельная маршрутизация: happ-vps routing"
}
CLI=/usr/local/sbin/happ-vps
# Management uses an existing panel. Never run provisioning from the installed CLI.
usage(){
  echo "happ-vps add     — создать клиента и показать ссылку с QR-кодом"
  echo "happ-vps list    — список клиентов без ключей"
  echo "happ-vps show 3  — повторно показать ссылку и QR-код клиента 3"
  echo "happ-vps panel   — показать команду для входа в 3x-ui"
  echo "happ-vps routing — показать профиль раздельной маршрутизации"
}
install_cli(){
  local tmp
  if [[ -e $CLI ]] && ! grep -Fxq '# happ-vps managed CLI v1' "$CLI"; then
    fail "Путь $CLI уже занят другой программой."
  fi
  tmp=$(mktemp "$CLI.XXXXXXXX")
  install -m 755 "$SELF" "$tmp"
  mv -fT "$tmp" "$CLI"
}
check_local(){
  [[ $(ss -H -lnt 'sport = :20530' | awk '{print $4}') == 127.0.0.1:20530 ]] || fail "Панель должна слушать только 127.0.0.1:20530."
}
manage(){
  check_local
  python3 -I -X utf8 - "$@" <<'MANAGER'
import json, re, secrets, sys, uuid, subprocess, ipaddress
from pathlib import Path
from urllib import request, parse, error

action,*args=sys.argv[1:]
def stop(reason):
    sys.exit(reason)

class NoRedirect(request.HTTPRedirectHandler):
    def redirect_request(self,*args,**kwargs):
        return None

opener=request.build_opener(request.ProxyHandler({}),NoRedirect())
info=Path('info.txt').read_text()
match=re.search(r'http://127\.0\.0\.1:20530/[a-zA-Z0-9_-]+/',info)
if not match: stop("Проверьте адрес панели в info.txt.")
url=match.group()
if action in ('panel','web'):
    ssh=re.search(r'^ssh -N -p (\d+) -L (127\.0\.0\.1:20530:127\.0\.0\.1:20530) ([a-zA-Z0-9_][a-zA-Z0-9_.-]*@[0-9.]+)$',info,re.M)
    if action=='panel' and ssh:
        port,forward,user=ssh.groups()
        print('В новом окне Git Bash на компьютере выполните:')
        command='happ-vps web' if user.startswith('root@') else 'sudo happ-vps web'
        print(f"ssh -t -o ExitOnForwardFailure=yes -p {port} -L {forward} {user} '{command}'")
    else:
        print(url)
        print('Данные при установке. Если меняли пароль, используйте новый.')
        for line in info.splitlines():
            if line.startswith(('Логин ', 'Пароль ')): print(line)
    sys.exit(0)

def obj(value):
    return json.loads(value) if isinstance(value,str) else value

def api(path,body=None):
    req=request.Request(url+'panel/api/'+path,data=json.dumps(body).encode() if body else None,
        headers={'Authorization':'Bearer '+token,'Content-Type':'application/json'})
    with opener.open(req,timeout=25) as response:
        payload=json.load(response)
    if payload.get('success') is not True: stop('3x-ui отклонил запрос. Проверьте список клиентов в панели.')
    return payload.get('obj')

def read_clients():
    row=api('inbounds/get/'+str(inbound))
    if row['protocol']!='vless' or row['port']!=443 or not row['enable']:
        stop('Проверьте активное подключение VLESS на 443 в панели.')
    settings=obj(row['settings'])
    if settings.get('decryption','none')!='none': stop('Нестандартное шифрование. Используйте экспорт в панели.')
    return settings['clients'],obj(row['streamSettings'])

def params(stream):
    if stream['network']!='xhttp' or stream['security']!='reality':
        stop('Ожидается XHTTP + REALITY. Для других типов используйте панель.')
    reality=stream['realitySettings']
    x=stream['xhttpSettings']
    import base64
    from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey
    from cryptography.hazmat.primitives.serialization import Encoding, PublicFormat
    profile=reality.get('settings') or {}
    pub=profile.get('publicKey')
    if not pub:
        key=X25519PrivateKey.from_private_bytes(base64.urlsafe_b64decode(reality['privateKey']+'=='))
        pub=base64.urlsafe_b64encode(key.public_key().public_bytes(Encoding.Raw,PublicFormat.Raw)).decode().rstrip('=')
    if not pub or not reality['serverNames'][0]: stop('Проверьте ключ и SNI в 3x-ui.')
    return parse.urlencode(dict(type='xhttp',encryption='none',security='reality',pbk=pub,
        fp=profile.get('fingerprint') or 'chrome',sni=reality['serverNames'][0],
        sid=reality['shortIds'][0],spx=profile.get('spiderX') or '/',
        path=x['path'],mode=x.get('mode') or 'auto',**({'host':x['host']} if x.get('host') else {})))

def indexed(clients):
    result={}
    for c in clients:
        name=c['email']
        n={'windows':1,'android':2}.get(name)
        m=re.fullmatch(r'client-([1-9][0-9]{0,8})',name)
        if m: n=int(m[1])
        if n is None: continue
        if n in result: stop('Конфликт имён клиентов. Проверьте 3x-ui.')
        result[n]=c
    return result

def render(n,c,query):
    if not c.get('enable',True): stop('Клиент отключён в панели.')
    if c.get('flow'): stop('Для изменённого Flow используйте экспорт из панели.')
    label=f'Клиент {n}'
    link=f"vless://{uuid.UUID(c['id'])}@{ip}:443?{query}#{parse.quote(label)}"
    print(label+'\n'+link,flush=True)
    try:
        subprocess.run(['qrencode','-t','UTF8','-m','4'],input=link.encode(),check=True)
    except (OSError,subprocess.CalledProcessError):
        print('Не удалось показать QR-код. Скопируйте ссылку выше.')

def run():
    global ip,token,inbound
    token=Path('api.key').read_text().strip() if Path('api.key').exists() else ''
    if not token:
        from shlex import split
        for line in Path('/etc/x-ui/install-result.env').read_text().splitlines():
            if line.startswith('XUI_API_TOKEN='):
                token=split(line)[0].partition('=')[2]
    if not token: stop('Нет токена API. См. README.')
    ip=ipaddress.IPv4Address(parse.urlsplit(Path('windows.txt').read_text().strip()).hostname)
    ids=[int(x['id']) for x in api('inbounds/list') if x['port']==443 and x['protocol']=='vless']
    if len(ids)!=1: stop('Не найдено единственное подключение VLESS на порту 443.')
    inbound=ids[0]
    clients,stream=read_clients()
    by_id=indexed(clients)
    if action=='list':
        for n,c in sorted(by_id.items()):
            status='включён' if c.get('enable',True) else 'отключён'
            print(f"Клиент {n} · {c['email']} · {status}")
        if len(clients)!=len(by_id): print('Остальные записи доступны в панели 3x-ui.')
        return
    query=params(stream)
    if action=='add':
        counter=Path('last-number')
        n=1+max([2,int(counter.read_text()) if counter.exists() else 0,*by_id])
        if n>999999999: stop('Исчерпаны номера клиентов.')
        c=dict(id=str(uuid.uuid4()),email=f'client-{n}',enable=True,flow='',subId=secrets.token_hex(8),
               limitIp=0,totalGB=0,expiryTime=0,reset=0)
        print(f'Добавляю клиента {n}. При обрыве сначала проверьте happ-vps list.',flush=True)
        api('clients/add',dict(client=c,inboundIds=[inbound]))
        clients,stream=read_clients()
        by_id=indexed(clients)
        if by_id.get(n,{}).get('id')!=c['id']: stop('Добавление не подтверждено. Проверьте happ-vps list.')
        counter.write_text(str(n))
        query=params(stream)
    else:
        n=int(args[0])
    if n not in by_id: stop('Нет такого клиента. Выполните happ-vps list.')
    render(n,by_id[n],query)

try:
    run()
except error.HTTPError as ex:
    stop(f'Ошибка API 3x-ui HTTP {ex.code}. Проверьте токен и адрес панели. См. README.')
except (OSError,ValueError,TypeError,KeyError,IndexError,AttributeError):
    stop('Проверьте доступ к API и настройки 3x-ui. Перед повторным добавлением выполните happ-vps list.')
MANAGER
}
if [[ -f $D/ready ]]; then
  [[ ! -L $D && $(stat -c '%u:%a' "$D") == 0:700 ]] || fail "Проверьте права на $D."
  cd "$D"
  case "${1:-}" in
    --upgrade) [[ $# == 1 ]] || fail "Лишние аргументы."; install_cli; echo "Команда happ-vps установлена. Профили сохранены."; usage ;;
    --show) manage show 1; manage show 2 ;;
    show) [[ $# == 2 && $2 =~ ^[1-9][0-9]{0,8}$ ]] || fail "Пример: happ-vps show 3"; manage "$@" ;;
    add|list|panel|web)
      [[ $# == 1 ]] || fail "Лишние аргументы."
      manage "$1"
      if [[ $1 == web ]]; then
        flock -u 9
        read -rp "Откройте ссылку выше в браузере. Для закрытия туннеля нажмите Enter." _ </dev/tty
      fi ;;
    routing) cat routing.txt ;;
    ""|help|--help) echo "Уже установлено."; usage ;;
    *) fail "Выполните happ-vps help." ;;
  esac
  exit 0
fi
[[ $SELF != "$CLI" ]] || fail "Установка не завершена."
finish_install(){
echo "4/4 Проверка Xray и передачи данных"
for i in {1..30}; do
  if ss -H -lntp 'sport = :443' | grep -i xray >/dev/null; then break; fi
  sleep 1
done
ss -H -lntp 'sport = :443' | grep -i xray >/dev/null || fail "Xray не слушает 443. Проверьте sudo journalctl -u x-ui -n 40"
# Local test with a temporary Xray client. No public SOCKS listener.
python3 - <<'PROBE'
from pathlib import Path
from urllib.parse import urlsplit, parse_qsl
import json, os, socket, subprocess, time, sys, tempfile
link=urlsplit(Path('windows.txt').read_text().strip())
q=dict(parse_qsl(link.query))
with socket.socket() as sock:
    sock.bind(('127.0.0.1',0))
    port=sock.getsockname()[1]
stream=dict(network=q['type'],security=q['security'],
    xhttpSettings=dict(path=q['path'],mode=q['mode']),
    realitySettings=dict(serverName=q['sni'],fingerprint=q['fp'],password=q['pbk'],shortId=q['sid'],spiderX='/'))
server=dict(address='127.0.0.1',port=443,id=link.username,encryption='none')
cfg=dict(inbounds=[dict(listen='127.0.0.1',port=port,protocol='socks',settings=dict(auth='noauth'))],
    outbounds=[dict(protocol='vless',settings=server,streamSettings=stream)])
exe=Path('/usr/local/x-ui/bin')/('xray-linux-arm64' if os.uname().machine=='aarch64' else 'xray-linux-amd64')
with open('probe.log','w') as log, tempfile.NamedTemporaryFile(suffix='.json',dir='.') as tmp:
    tmp.write(json.dumps(cfg).encode())
    tmp.flush()
    p=subprocess.Popen([str(exe),'run','-c',tmp.name],stdout=log,stderr=log)
    try:
        time.sleep(1)
        for site in ('https://example.org/','https://www.cloudflare.com/cdn-cgi/trace'):
            if p.poll() is not None: break
            if subprocess.run(['curl','-q','--noproxy','','--proxy',f'socks5h://127.0.0.1:{port}',
                '-fsS','--max-time','14','-o','/dev/null',site],stderr=log).returncode==0:
                print('HTTPS через локальный клиент Xray работает.')
                break
        else:
            sys.exit('Тест HTTPS не прошёл. Внешний 443 закрыт. См. /root/happ-vps/probe.log')
        if p.poll() is not None: sys.exit('Ошибка запуска клиента. См. /root/happ-vps/probe.log')
    finally:
        if p.poll() is None: p.terminate()
        try: p.wait(timeout=3)
        except subprocess.TimeoutExpired: p.kill(); p.wait()
PROBE
ufw allow 443/tcp
chmod 600 "$D"/*.txt "$D/install.log"
install_cli
touch "$D/ready"
echo "Готово. Для повторного просмотра: happ-vps show 1 или happ-vps show 2"
show
}

if [[ ${1:-} == --resume && $# == 1 ]]; then
  [[ -d $D && ! -L $D && $(stat -c '%u:%a' "$D") == 0:700 ]] || fail "Нет защищённого каталога установки."
  for file in windows.txt android.txt info.txt install.log probe.log start.sh; do
    [[ -f $D/$file && ! -L $D/$file ]] || fail "Не найден $file. Продолжение отменено."
  done
  systemctl is-active --quiet x-ui || fail "Служба x-ui не запущена."
  [[ $(ss -H -lnt 'sport = :20530' | awk '{print $4}') == 127.0.0.1:20530 ]] || fail "Проверьте адрес панели."
  ufw status | grep '^Status: active' >/dev/null || fail "UFW не активен."
  cd "$D"
  finish_install
  exit 0
fi
[[ $# == 0 ]] || fail "Неизвестный параметр."
source /etc/os-release
[[ $ID == ubuntu && $VERSION_ID =~ ^(22\.04|24\.04)$ && -d /run/systemd/system ]] || fail "Нужна Ubuntu Server 22.04 или 24.04."
[[ $(uname -m) =~ ^(x86_64|aarch64)$ ]] || fail "Нужна amd64 или arm64."
for item in "$D" /etc/x-ui /usr/local/x-ui /usr/bin/x-ui /etc/systemd/system/x-ui.service /var/lib/docker; do
  [[ ! -e $item ]] || fail "Найден $item. Скрипт только для чистой системы. Если установка прервалась, проверьте $D/install.log."
done
read -r _ _ ip port <<< "${SSH_CONNECTION:-}"
[[ $port =~ ^[1-9][0-9]{0,4}$ ]] || fail 'Подключитесь через SSH и используйте sudo env SSH_CONNECTION="$SSH_CONNECTION" bash install.sh'
ss -H -lntp "sport = :$port" | grep -E '"(sshd|systemd)"' >/dev/null || fail "Порт SSH не подтверждён."
ports=$(ss -H -lnt 'sport = :443 or sport = :20530')
[[ -z $ports ]] || fail "Порт 443 или 20530 уже занят."
login=${SUDO_USER:-root}
echo "SSH $port останется открыт. UFW закроет другие входящие порты, кроме TCP 443."
echo "Установщик 3x-ui $version будет загружен из GitHub и запущен от root."
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a
echo "1/4 Установка пакетов Ubuntu"
apt-get update -qq
apt-get install -y -qq ca-certificates curl openssl ufw python3 python3-cryptography qrencode >/dev/null
valid_ip(){ python3 -c 'import ipaddress,sys; a=ipaddress.ip_address(sys.argv[1]);sys.exit(not (a.version==4 and a.is_global and not a.is_multicast))' "$1" 2>/dev/null; }
if ! valid_ip "$ip"; then
  read -rp 'Введите публичный IPv4 из кабинета хостера: ' ip </dev/tty
  valid_ip "$ip" || fail "Некорректный публичный IPv4."
fi
[[ $(ufw status) == 'Status: inactive' ]] || fail "UFW уже включён. Существующие правила не меняю."
grep -qx 'IPV6=yes' /etc/default/ufw || fail "Нужна стандартная поддержка IPv6 в UFW."
rules=$(ufw show added)
if grep -q '^ufw ' <<<"$rules"; then fail "В UFW уже есть правила."; fi
host=
for site in www.microsoft.com www.apple.com; do
  result=$(timeout 10 openssl s_client -connect "$site:443" -servername "$site" -verify_hostname "$site" -verify_return_error -tls1_3 -alpn h2 </dev/null 2>&1) || continue
  if [[ $result == *"ALPN protocol: h2"* ]]; then host=$site; break; fi
done
[[ -n $host ]] || fail "Проверка TLS для REALITY не прошла. Проверьте сеть и время на VPS."
mkdir -m 700 "$D"
install -m 700 "$0" "$D/start.sh"
cd "$D"
trap 'echo "Ошибка в строке $LINENO. См. $D/install.log. Не публикуйте журнал с паролями." >&2' ERR
curl -fsSL --retry 3 "https://raw.githubusercontent.com/MHSanaei/3x-ui/$version/install.sh" -o upstream.sh
echo 'e49438bffd86e2dce46ea61cb612e622fb9e109cdcfc46661b20f76d9eff4238  upstream.sh' | sha256sum -c -
bash -n upstream.sh
for flag in XUI_NONINTERACTIVE XUI_PANEL_PORT XUI_WEB_BASE_PATH XUI_SSL_MODE XUI_USERNAME XUI_PASSWORD verify_release_checksum; do
  grep -q "$flag" upstream.sh || fail "Установщик не поддерживает $flag."
done
echo "2/4 Настройка UFW и панели"
ufw allow "$port/tcp"
ufw default deny incoming
ufw default allow outgoing
ufw deny 20530/tcp
ufw --force enable
user="u$(openssl rand -hex 6)"
pass=$(openssl rand -hex 20)
base=$(openssl rand -hex 12)
url="http://127.0.0.1:20530/$base/"
panel_info(){
  printf 'Для панели запустите в Git Bash или PowerShell и оставьте окно открытым:\nssh -N -p %s -L 127.0.0.1:20530:127.0.0.1:20530 %s@%s\nОткройте %s\nЛогин %s\nПароль %s\n' "$port" "$login" "$ip" "$url" "$user" "$pass" > "$D/info.txt"
}
panel_info
protect(){
  echo "Не удалось проверить панель. Останавливаю x-ui. См. $D/install.log" >&2
  systemctl disable --now x-ui >/dev/null 2>&1 || true
}
trap protect ERR
XUI_NONINTERACTIVE=1 XUI_DB_TYPE=sqlite XUI_PANEL_PORT=20530 XUI_SSL_MODE=none \
XUI_USERNAME="$user" XUI_PASSWORD="$pass" XUI_WEB_BASE_PATH="$base" \
bash "$D/upstream.sh" "$version" 9>&- </dev/null >"$D/install.log" 2>&1
systemctl stop x-ui
cd /usr/local/x-ui
./x-ui setting -listenIP 127.0.0.1 >>"$D/install.log" 2>&1
sed -n 's/^XUI_API_TOKEN=/apiToken: /p' /etc/x-ui/install-result.env > "$D/token.txt"
if ! grep -Eq '^apiToken: [a-zA-Z0-9._-]{16,}$' "$D/token.txt"; then
  ./x-ui setting -getApiToken -tokenName install > "$D/token.txt"
fi
systemctl enable --now x-ui
check_panel(){
  for i in {1..30}; do
    if curl --noproxy '*' -fsS --max-time 2 "$url" -o /dev/null 2>/dev/null; then break; fi
    sleep 1
  done
  systemctl is-active --quiet x-ui
  [[ $(ss -H -lnt 'sport = :20530' | awk '{print $4}') == 127.0.0.1:20530 ]]
  curl --noproxy '*' -fsS --max-time 5 "$url" -o /dev/null
  ufw status | grep '^Status: active' >/dev/null
}
check_panel
cd "$D"
echo "3/4 Создание клиентов 1 и 2"
python3 - "$ip" "$host" "$url" yes <<'PY'
import base64, json, re, secrets, sys, uuid, urllib.request, urllib.parse
from pathlib import Path
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey
from cryptography.hazmat.primitives.serialization import Encoding, PrivateFormat, PublicFormat, NoEncryption
ip,host,url,split=sys.argv[1:]
token=re.search(r'apiToken:\s*([^\s\x1b]+)',Path('token.txt').read_text())
if not token: sys.exit("3x-ui не выдал токен API.")
def enc(b): return base64.urlsafe_b64encode(b).decode().rstrip('=')
key=X25519PrivateKey.generate()
pub=enc(key.public_key().public_bytes(Encoding.Raw,PublicFormat.Raw))
priv=enc(key.private_bytes(Encoding.Raw,PrivateFormat.Raw,NoEncryption()))
sid=secrets.token_hex(8)
path='/'+secrets.token_hex(12)
clients=[dict(id=str(uuid.uuid4()),email=name,enable=True,flow='',subId=secrets.token_hex(8),
              limitIp=0,totalGB=0,expiryTime=0,reset=0) for name in ('client-1','client-2')]
reality=dict(show=False,dest=host+':443',xver=0,serverNames=[host],privateKey=priv,
             shortIds=[sid],settings=dict(publicKey=pub,fingerprint='chrome',serverName=host,spiderX='/'))
body=dict(enable=True,remark='Happ',listen='',port=443,protocol='vless',expiryTime=0,total=0,
          settings=dict(clients=clients,decryption='none',encryption='none'),
          streamSettings=dict(network='xhttp',security='reality',realitySettings=reality,
                              xhttpSettings=dict(path=path,mode='auto',host='')),
          sniffing=dict(enabled=False,destOverride=['http','tls']))
opener=urllib.request.build_opener(urllib.request.ProxyHandler({}))
def api(endpoint,data=None):
    req=urllib.request.Request(url+'panel/api/inbounds/'+endpoint,
        data=json.dumps(data).encode() if data else None,
        headers={'Authorization':'Bearer '+token.group(1),'Content-Type':'application/json'})
    with opener.open(req,timeout=30) as resp: result=json.load(resp)
    if result.get('success') is not True: sys.exit("Ошибка API 3x-ui: "+str(result.get('msg','')))
    return result.get('obj')
api('add',body)
saved=next((x for x in api('list') if x.get('port')==443 and x.get('enable')),None)
if not saved: sys.exit('3x-ui не сохранил подключение.')
if 'id' in saved: saved=api('get/'+str(saved['id']))
settings=saved['settings']
if isinstance(settings,str): settings=json.loads(settings)
if {c['id'] for c in clients}!={c['id'] for c in settings['clients']}: sys.exit('Проверьте клиентов в панели.')
query=urllib.parse.urlencode(dict(type='xhttp',encryption='none',security='reality',
    pbk=pub,fp='chrome',sni=host,sid=sid,spx='/',path=path,mode='auto'))
for n,(c,name) in enumerate(zip(clients,('windows','android')),1):
    Path(name+'.txt').write_text(f"vless://{c['id']}@{ip}:443?{query}#{urllib.parse.quote('Клиент '+str(n))}\n")
if split=='yes':
    rules=dict(Name='VPS-LAN-RU',GlobalProxy='true',DomainStrategy='AsIs',FakeDNS='false',
        DirectSites=['domain:ru','domain:xn--p1ai','domain:su','domain:local','domain:localhost'],
        DirectIp=['10.0.0.0/8','172.16.0.0/12','192.168.0.0/16','127.0.0.0/8','169.254.0.0/16','::1/128','fc00::/7','fe80::/10'])
    Path('routing.txt').write_text('happ://routing/onadd/'+base64.b64encode(json.dumps(rules).encode()).decode()+'\n')
PY
sed -n 's/^apiToken: //p' "$D/token.txt" > "$D/api.key"
chmod 600 "$D/api.key"
rm -f "$D/token.txt"
systemctl restart x-ui
check_panel
trap 'echo "Ошибка в строке $LINENO. Проверьте /root/happ-vps." >&2' ERR
finish_install
