# xray-mikrotik-gateway

Прозрачный Xray-шлюз для двух сценариев:

1. **Трафик Docker на Linux-хосте** — выбранные Docker-подсети автоматически отправляются в Xray.
2. **Транзитный трафик из домашней LAN** — MikroTik отправляет выбранных клиентов или подсети на Linux-шлюз, а Linux заворачивает этот трафик в Xray.

Репозиторий сделан так, чтобы оператор заполнил один файл `.env`, выполнил одну команду настройки на Linux и вручную добавил policy routing на MikroTik.

---

## Что делает эта схема

Linux-хост запускает Xray в Docker и перехватывает трафик до того, как он покинет машину:

- **UDP** отправляется в Xray через **TPROXY** на порт `12345`
- **TCP** отправляется в Xray через **REDIRECT** на порт `12346`
- **policy routing** с `fwmark` отправляет помеченные пакеты в таблицу маршрутизации `100`
- Xray после этого пересылает их на ваш **VPS** по **VLESS + REALITY**

### Что попадает в туннель

Трафик выбирается по **источнику**:

- в Docker-режиме: по `DOCKER_SUBNETS`
- в режиме LAN transit: по `LAN_SOURCE_CIDRS` и/или `LAN_INTERFACES`

### Что **не** попадает в туннель

Трафик исключается по **назначению**:

- RFC1918 / служебные сети
- loopback / multicast / broadcast диапазоны
- IP вашего **VPS**
- сети из `LOCAL_BYPASS_CIDRS`
- сети из `EXTRA_BYPASS_CIDRS`

Вот ключевая логика:

- **правила по source** решают, **чей** трафик мы перехватываем
- **правила bypass по destination** решают, **куда трафик должен идти локально**

Пример:

- `172.16.254.11 -> 172.16.254.12` остаётся локально, если `172.16.254.0/24` указан в `LOCAL_BYPASS_CIDRS`
- `172.16.254.11 -> 8.8.8.8` идёт в Xray, потому что адрес назначения не локальный

---

## Структура репозитория

```text
.
├── .env.example
├── config.json.template
├── docker-compose.yml
├── mikrotik-example.rsc
├── README.md
├── setup.sh
├── verify.sh
└── xray-policy-routing.service
```

---

## Требования

На Linux-шлюзе:

- Ubuntu/Debian-подобный Linux
- Docker + Docker Compose plugin
- `iptables`
- `python3`
- `curl`
- `nsenter` (опционально, только для проверки контейнера в `verify.sh`)

Рекомендуется:

- `iptables-persistent` / `netfilter-persistent`

Установка базовых пакетов:

```bash
sudo apt-get update
sudo apt-get install -y docker.io docker-compose-plugin iptables python3 curl iptables-persistent
```

---

## Быстрый старт

### 1. Скопируйте репозиторий на Linux-хост

Рекомендуемый путь:

```bash
sudo mkdir -p /opt/xray-mikrotik-gateway
sudo chown "$USER":"$USER" /opt/xray-mikrotik-gateway
cd /opt/xray-mikrotik-gateway
```

Скопируйте туда файлы репозитория.

### 2. Создайте `.env`

```bash
cp .env.example .env
nano .env
```

Минимальные поля, которые нужно заполнить:

```dotenv
VPS_IP=144.31.247.32
VPS_PORT=443
VLESS_UUID=...
VLESS_FLOW=xtls-rprx-vision
VLESS_SERVER_NAME=example.com
REALITY_PUBLIC_KEY=...
REALITY_SHORT_ID=...

LINUX_GATEWAY_IP=172.16.254.10
HOME_LAN_CIDR=172.16.254.0/24
LOCAL_BYPASS_CIDRS=172.16.254.0/24
DOCKER_SUBNETS=172.21.0.0/16,172.22.0.0/16
LAN_SOURCE_CIDRS=
LAN_INTERFACES=
```

### 3. Установите всё на Linux

```bash
sudo ./setup.sh install
```

Эта команда:

- срендерит `config.json` из `config.json.template`
- запишет `/etc/sysctl.d/98-xray-gateway.conf`
- применит `sysctl`
- добавит `ip rule` + таблицу маршрутизации `100`
- создаст цепочки `iptables` и хуки в `PREROUTING`
- установит и включит `xray-policy-routing.service`
- поднимет Docker-стек
- сохранит правила iptables через `netfilter-persistent`, если он установлен

### 4. Проверьте работу

```bash
sudo ./verify.sh
```

Опционально: проверка из конкретного контейнера:

```bash
sudo ./verify.sh yandex-likes-bot
```

---

## Как работает Linux-часть

### 1. `sysctl`

`setup.sh` записывает:

- `net.ipv4.tcp_fwmark_accept=1`
- `net.ipv4.fwmark_reflect=1`
- `net.ipv4.conf.*.rp_filter=0`

Зачем:

- TPROXY требует корректной обработки помеченных пакетов
- reverse path filtering должен быть отключён для прозрачного перехвата

### 2. Policy routing

Скрипт создаёт:

```bash
ip rule add fwmark 1 lookup 100 priority 32765
ip route add local default dev lo table 100
```

Смысл:

- пакеты с меткой `1` ищутся в таблице `100`
- таблица `100` отправляет их в локальный loopback, чтобы Xray мог прозрачно их принять

Проверка:

```bash
ip rule show
ip route show table 100
```

Ожидаемая идея вывода:

```text
32765: from all fwmark 0x1 lookup 100
local default dev lo scope host
```

### 3. Цепочки iptables

Скрипт создаёт две цепочки:

- `XRAY_GATEWAY_UDP` в таблице **mangle**
- `XRAY_GATEWAY_TCP` в таблице **nat**

#### UDP

Логика правил такая:

```bash
iptables -t mangle -A XRAY_GATEWAY_UDP -d <bypass-cidr> -j RETURN
iptables -t mangle -A XRAY_GATEWAY_UDP -p udp -j TPROXY --on-port 12345 --tproxy-mark 1/1
```

#### TCP

Логика правил такая:

```bash
iptables -t nat -A XRAY_GATEWAY_TCP -d <bypass-cidr> -j RETURN
iptables -t nat -A XRAY_GATEWAY_TCP -p tcp -j REDIRECT --to-ports 12346
```

#### Хуки в PREROUTING

Трафик цепляется по **источнику**:

```bash
iptables -t mangle -A PREROUTING -s 172.21.0.0/16 -p udp -j XRAY_GATEWAY_UDP
iptables -t nat    -A PREROUTING -s 172.21.0.0/16 -p tcp -j XRAY_GATEWAY_TCP
```

или по входящему интерфейсу для LAN transit:

```bash
iptables -t mangle -A PREROUTING -i br0 -p udp -j XRAY_GATEWAY_UDP
iptables -t nat    -A PREROUTING -i br0 -p tcp -j XRAY_GATEWAY_TCP
```

---

## Сценарий только для Docker

Используйте это, если хотите отправлять через Xray только контейнеры на Linux-хосте.

Пример `.env`:

```dotenv
DOCKER_SUBNETS=172.21.0.0/16,172.22.0.0/16
LAN_SOURCE_CIDRS=
LAN_INTERFACES=
LOCAL_BYPASS_CIDRS=172.16.254.0/24
```

Это означает:

- перехватываются пакеты **от контейнеров**
- трафик в домашнюю LAN остаётся локальным
- трафик в интернет идёт в туннель

---

## Сценарий LAN transit через MikroTik

Используйте это, если Linux выступает шлюзом для части клиентов или подсетей, выбранных на MikroTik.

Пример `.env`:

```dotenv
DOCKER_SUBNETS=
LAN_SOURCE_CIDRS=172.16.254.0/24
LAN_INTERFACES=enp3s0
LOCAL_BYPASS_CIDRS=172.16.254.0/24
```

Это означает:

- пакеты из вашей домашней LAN перехватываются на Linux
- локальный east-west трафик остаётся локальным
- трафик в интернет идёт в Xray

Можно использовать:

- `LAN_SOURCE_CIDRS`
- `LAN_INTERFACES`
- или оба варианта сразу

---

## Сторона MikroTik

Linux делает заворачивание в Xray.
MikroTik должен только **отправить выбранный трафик на Linux-шлюз**.

### Пример для RouterOS v7

Смотри `mikrotik-example.rsc`.

Эквивалентные команды:

```rsc
/routing/table/add fib name=xray
/ip/route/add dst-address=0.0.0.0/0 gateway=172.16.254.10 routing-table=xray
/routing/rule/add src-address=172.16.254.0/24 action=lookup-only-in-table table=xray
```

### Где это смотреть в Winbox

- **Routing -> Tables** — таблица `xray`
- **Routing -> Rules** — какая подсеть или какой клиент отправляется в таблицу `xray`
- **IP -> Routes** — дефолтный маршрут внутри таблицы `xray`

То есть на вопрос «где в Winbox видно, что мы отправляем трафик в Xray?» ответ такой:

- не в самом Xray
- на MikroTik это видно в **Routing -> Rules** и в таблице маршрутизации **xray**
- на Linux это видно через `iptables`, `ip rule` и логи Xray

---

## Частые кастомизации

### Я хочу, чтобы домашняя подсеть `172.16.254.0/24` ходила в VPN для интернета, но локальный трафик оставался локальным

Это как раз штатный сценарий:

```dotenv
LAN_SOURCE_CIDRS=172.16.254.0/24
LOCAL_BYPASS_CIDRS=172.16.254.0/24
```

Результат:

- `172.16.254.11 -> 172.16.254.12` остаётся локально
- `172.16.254.11 -> 8.8.8.8` идёт в Xray

### Я хочу одновременно Docker + LAN transit

Просто заполняете оба параметра:

```dotenv
DOCKER_SUBNETS=172.21.0.0/16,172.22.0.0/16
LAN_SOURCE_CIDRS=172.16.254.0/24
LAN_INTERFACES=enp3s0
LOCAL_BYPASS_CIDRS=172.16.254.0/24
```

---

## Сохранение после ребута

Персистентность достигается **двумя слоями**:

1. `xray-policy-routing.service` заново применяет routing/sysctl/iptables и поднимает Docker при старте системы
2. если установлен `iptables-persistent`, он тоже восстанавливает сохранённые правила iptables

Проверка сервиса:

```bash
systemctl status xray-policy-routing.service
systemctl is-enabled xray-policy-routing.service
```

---

## Полезные команды

### Применить изменения после редактирования `.env`

```bash
sudo ./setup.sh apply
sudo docker compose up -d
```

### Только пересобрать config

```bash
./setup.sh render
```

### Удалить policy routing и iptables-правила

```bash
sudo ./setup.sh remove
```

### Смотреть логи

```bash
sudo docker logs -f xray-gw
```

---

## Диагностика проблем

### `zsh: command not found: jq`

Для этого репозитория `jq` **не нужен**.
Проверка JSON делается через Python:

```bash
python3 -m json.tool config.json
```

### `docker exec ... sh: executable file not found`

Образ Xray минималистичный и может не содержать `sh`.
Это нормально.
Смотрите конфиг из **файла на хосте** (`./config.json`), а не пытайтесь зайти в контейнер shell'ом.

### UDP работает, а TCP нет

Проверьте:

```bash
iptables -t nat -L XRAY_GATEWAY_TCP -n -v
sudo docker logs --since=20s xray-gw
```

Вы должны увидеть:

- растущие счётчики в `XRAY_GATEWAY_TCP`
- логи Xray вида `accepted tcp:... [docker-redir -> proxy]`

### После ребута DNS / TCP не работают

Проверьте:

```bash
ip rule show
ip route show table 100
systemctl status xray-policy-routing.service
sudo ./verify.sh
```

---

## Замечания по безопасности и дизайну

- Этот репозиторий специально сфокусирован именно на **механике маршрутизации**.
- `config.json.template` рассчитан на **VLESS + REALITY over TCP**.
- Если на VPS у вас другой transport/outbound, меняйте только секцию **outbound**, а inbound и routing-логику оставляйте как есть.

---

## Типовой сценарий развёртывания у кого-то дома

1. Ставите Linux-хост с Docker в локальную сеть
2. Назначаете ему статический LAN IP
3. Копируете репозиторий в `/opt/xray-mikrotik-gateway`
4. Заполняете `.env`
5. Выполняете `sudo ./setup.sh install`
6. На MikroTik создаёте таблицу маршрутизации `xray`
7. Добавляете в таблицу `xray` дефолтный маршрут на IP Linux-шлюза
8. Добавляете policy rule для нужной подсети или IP клиента, который должен идти через Xray
9. Выполняете `sudo ./verify.sh`
10. Проверяете работу с клиента или из Docker-контейнера

Это и есть вся сквозная схема развёртывания.
