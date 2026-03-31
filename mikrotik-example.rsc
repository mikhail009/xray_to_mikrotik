# Пример для RouterOS v7
# Перед импортом замените значения на свои.

# 1) Создаём отдельную таблицу маршрутизации для трафика,
#    который должен идти на Linux-шлюз с Xray
/routing/table/add fib name=xray

# 2) Дефолтный маршрут ВНУТРИ таблицы xray указывает на Linux-шлюз в вашей LAN
/ip/route/add dst-address=0.0.0.0/0 gateway=LINUX_GATEWAY_IP routing-table=xray comment="Xray через Linux-шлюз"

# 3) Правило policy routing: пакеты ИЗ выбранной LAN-подсети используют таблицу xray
/routing/rule/add src-address=HOME_LAN_CIDR action=lookup-only-in-table table=xray comment="Отправлять выбранных клиентов в Linux Xray gateway"

# Примечания:
# - Основная таблица маршрутизации не меняется и продолжает использовать обычный WAN.
# - В Winbox это видно здесь:
#   Routing -> Tables
#   Routing -> Rules
#   IP -> Routes (отфильтровать по routing-table=xray)
