#!/usr/bin/env bash
# Fresh Ubuntu Server 22.04/24.04 only. Run from an interactive SSH terminal.
set -Eeuo pipefail
export LC_ALL=C PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
unset XUI_ALLOW_UNVERIFIED_UPDATE
[[ $EUID == 0 ]] || { echo "Запустите от root."; exit 1; }
exec 9>/run/happ-vps.lock
flock -n 9 || { echo "Установка уже идёт."; exit 1; }
D=/root/happ-vps
version=v3.13.0
fail(){ echo "Стоп. $*" >&2; exit 1; }
[[ -t 1 && -r /dev/tty ]] || fail "Нужен терминал SSH."
show(){
  echo "Данные панели: sudo cat /root/happ-vps/info.txt"
  echo "Windows — скопируйте всю строку в Happ:"
  cat "$D/windows.txt"
  echo "Android — отсканируйте в Happ или скопируйте ссылку:"
  cat "$D/android.txt"
  tr -d '\n' < "$D/android.txt" | qrencode -t UTF8 -m 2 || echo "Используйте ссылку выше."
  if [[ -f $D/routing.txt ]]; then
    echo "Необязательно: для прямого доступа к .ru, .рф, .su и локальной сети импортируйте в Happ отдельно:"
    cat "$D/routing.txt"
  fi
}
if [[ -f $D/ready ]]; then
  if [[ ${1:-} == --show ]]; then show; else echo "Уже установлено. Для просмотра: sudo bash /root/happ-vps/start.sh --show"; fi
  exit 0
fi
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
touch "$D/ready"
echo "Готово. Для повторного просмотра: sudo bash /root/happ-vps/start.sh --show"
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
  printf 'Для панели запустите в Windows PowerShell и оставьте окно открытым:\nssh -N -p %s -L 127.0.0.1:20530:127.0.0.1:20530 %s@%s\nОткройте %s\nЛогин %s\nПароль %s\n' "$port" "$login" "$ip" "$url" "$user" "$pass" > "$D/info.txt"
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
echo "3/4 Создание подключений Windows и Android"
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
              limitIp=0,totalGB=0,expiryTime=0,reset=0) for name in ('windows','android')]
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
for c in clients:
    name=c['email']
    Path(name+'.txt').write_text(f"vless://{c['id']}@{ip}:443?{query}#{name}\n")
if split=='yes':
    rules=dict(Name='VPS-LAN-RU',GlobalProxy='true',DomainStrategy='AsIs',FakeDNS='false',
        DirectSites=['domain:ru','domain:xn--p1ai','domain:su','domain:local','domain:localhost'],
        DirectIp=['10.0.0.0/8','172.16.0.0/12','192.168.0.0/16','127.0.0.0/8','169.254.0.0/16','::1/128','fc00::/7','fe80::/10'])
    Path('routing.txt').write_text('happ://routing/onadd/'+base64.b64encode(json.dumps(rules).encode()).decode()+'\n')
PY
rm -f "$D/token.txt"
systemctl restart x-ui
check_panel
trap 'echo "Ошибка в строке $LINENO. Проверьте /root/happ-vps." >&2' ERR
finish_install
