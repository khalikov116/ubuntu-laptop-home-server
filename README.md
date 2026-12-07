# Ubuntu Laptop Home Server — 24/7 Headless Server Setup

Пошаговое руководство, готовые конфиги `systemd` и скрипты для превращения старого ноутбука на **Ubuntu 24.04 LTS** (или Debian/Ubuntu) в тихий круглосуточный домашний сервер без графической оболочки и со стабильным HTTPS-доступом.

---

## Что нужно предустановить

### На самом ноутбуке (Ubuntu)
```bash
sudo apt update && sudo apt upgrade -y
sudo apt install -y \
  openssh-server \
  curl \
  git \
  sqlite3 \
  python3 \
  python3-venv \
  lm-sensors \
  tlp
```

* **`openssh-server`** — удалённое управление с основного компьютера по SSH.
* **`curl`, `git`** — загрузка утилит и кода приложения.
* **`sqlite3`** — горячий бэкап базы данных без остановки сервера.
* **`python3`, `python3-venv`** + **`uv`** — быстрый запуск Python-бэкенда (FastAPI).
* **`lm-sensors`** — чтение температур процессора/SSD.
* **`tlp`** — управление питанием и порогом заряда батареи (защита от вздутия при работе 24/7 от розетки).
* **`cloudflared`** и/или **`tailscale`** — бесплатный защищённый HTTPS-доступ без «белого IP» и проброса портов на роутере.

### Установка `uv`, `cloudflared` и `tailscale`

1. **Пакетный менеджер Python `uv`:**
   ```bash
   curl -LsSf https://astral.sh/uv/install.sh | sh
   ```
2. **Cloudflare Tunnel (`cloudflared`, amd64):**
   ```bash
   mkdir -p ~/.local/bin
   curl -fL https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-amd64 -o ~/.local/bin/cloudflared
   chmod +x ~/.local/bin/cloudflared
   ```
3. **Tailscale (рекомендуется для SSH из любой сети и постоянного адреса Funnel):**
   ```bash
   curl -fsSL https://tailscale.com/install.sh | sh
   sudo tailscale up
   ```

---

## Быстрая настройка ноутбука шаг за шагом

### 1. SSH-ключи (вход без пароля с Mac/ПК)
На основном компьютере (если ключа ещё нет):
```bash
ssh-keygen -t ed25519
ssh-copy-id <YOUR_USER>@<LAPTOP_LOCAL_IP>
```
Локальный IP ноутбука можно узнать командой `hostname -I`.

### 2. Работа с закрытой крышкой (без засыпания и с отключением подсветки экрана)
Установите конфиг [`configs/laptop-server-lid.conf`](configs/laptop-server-lid.conf) и замаскируйте режимы сна:
```bash
sudo mkdir -p /etc/systemd/logind.conf.d
sudo cp configs/laptop-server-lid.conf /etc/systemd/logind.conf.d/laptop-server-lid.conf
sudo systemctl restart systemd-logind
sudo systemctl mask sleep.target suspend.target hibernate.target hybrid-sleep.target
```
Либо запустите готовый скрипт [`scripts/setup-headless-laptop.sh`](scripts/setup-headless-laptop.sh).

В текстовом режиме (без GNOME) подсветка экрана может продолжать гореть даже при закрытой крышке. Чтобы она полностью выключалась при закрытии крышки и включалась при открытии, установите [`scripts/lid-backlight.sh`](scripts/lid-backlight.sh) и [`systemd/lid-backlight.service.example`](systemd/lid-backlight.service.example):
```bash
sudo cp scripts/lid-backlight.sh /usr/local/bin/lid-backlight.sh
sudo chmod +x /usr/local/bin/lid-backlight.sh
sudo cp systemd/lid-backlight.service.example /etc/systemd/system/lid-backlight.service
sudo systemctl daemon-reload
sudo systemctl enable --now lid-backlight.service
```

### 3. Отключение графической оболочки (экономия RAM)
Если ноутбук используется только как сервер, переключите загрузку в текстовый режим:
```bash
sudo systemctl set-default multi-user.target
sudo systemctl stop gdm   # или gdm3 / lightdm в зависимости от системы
```
Вернуть рабочий стол обратно можно одной командой: `sudo systemctl set-default graphical.target && sudo systemctl start gdm`.

### 4. Системный Wi-Fi без авторизации пользователя
Чтобы после перезагрузки ноутбук подключался к Wi-Fi сразу (без входа на экран логина), сделайте подключение доступным для всей системы:
```bash
nmcli connection show
sudo nmcli connection modify "<WIFI_NAME>" connection.permissions "" connection.autoconnect yes
```
*(Если есть возможность подключить Ethernet-кабель — лучше использовать провод.)*

### 5. Автозапуск бэкенда через `systemd`
Скопируйте шаблон [`systemd/app-server.service.example`](systemd/app-server.service.example), замените `<YOUR_USER>` на имя пользователя в Ubuntu и включите сервис:
```bash
sudo cp systemd/app-server.service.example /etc/systemd/system/app-server.service
sudo nano /etc/systemd/system/app-server.service
sudo systemctl daemon-reload
sudo systemctl enable --now app-server.service
```

### 6. Публичный HTTPS-доступ без белого IP
**Быстрый вариант (Quick Tunnel, ссылка меняется при перезапуске):**
В шаблоне [`systemd/cloudflared-tunnel.service.example`](systemd/cloudflared-tunnel.service.example) сразу включён флаг `--protocol http2` (по TCP/HTTP2 туннель работает стабильнее в сетях, которые режут UDP/QUIC).
```bash
sudo cp systemd/cloudflared-tunnel.service.example /etc/systemd/system/cloudflared-tunnel.service
sudo nano /etc/systemd/system/cloudflared-tunnel.service
sudo systemctl daemon-reload
sudo systemctl enable --now cloudflared-tunnel.service
./scripts/tunnel-url.sh
```

**Постоянный HTTPS-адрес для общего доступа:**
* **Tailscale Funnel (бесплатно, без домена):**
  ```bash
  sudo tailscale funnel --bg 8000
  ```
  Выдаст постоянный HTTPS-адрес вида `https://<hostname>.<tailnet>.ts.net`.
* **Cloudflare Named Tunnel (свой домен ~\5–10\$/год):**
  привяжите свой домен к Cloudflare, выполните `cloudflared tunnel login && cloudflared tunnel create home-api` и укажите `tunnel run home-api` в `cloudflared-tunnel.service`.

---

## Полезные настройки для работы 24/7

* **Защита батареи от вздутия:** если контроллер ноутбука поддерживает пороги заряда (ThinkPad, ASUS, Lenovo, Dell и др.), ограничьте заряд до 60–80%:
  ```bash
  echo 80 | sudo tee /sys/class/power_supply/BAT0/charge_control_end_threshold
  ```
  Или настройте `START_CHARGE_THRESH_BAT0=60` / `STOP_CHARGE_THRESH_BAT0=80` в `/etc/tlp.conf` и включите `sudo systemctl enable --now tlp`.
* **Регулярный горячий бэкап SQLite:** используйте [`scripts/backup-sqlite.sh`](scripts/backup-sqlite.sh) (добавьте в `crontab -e`, например запуск каждый день в `03:30`).
* **Удалённый мониторинг температуры и RAM:** в репозитории есть шаблон [`scripts/deploy-monitoring.sh.example`](scripts/deploy-monitoring.sh.example) для выката обновлений и проверки `/api/v1/system/status`.

---

## Локальные LLM на ноутбуке-сервере + нативный виджет для macOS (`LaptopLLMBar`)

Ноутбук с **16 ГБ RAM** и **NVMe SSD** может работать как удалённый ИИ-узел через Tailscale SSH без нагрузки на основной Mac:

* **Ollama (`qwen3.5:4b` и `qwen3.5:9b`)** — для быстрого разбора логов, суммаризации (`--fast`, ~12.6 tok/s) и черновиков кода/тестов (`--code`, ~7 tok/s).
* **`llama.cpp` + `Qwen4-35B-A3B-abliterated` (`UD-IQ2_XS`)** — 35B MoE (~3B активных параметров на токен, ~10–12 tok/s на CPU). Благодаря флагам `--load-mode mmap --lazy-mode on` 10.7 GiB таблица n-грамм остаётся на NVMe SSD и читается по требованию, оставляя ~12.8 GiB RAM свободными во время генерации.
* **Умная экономия RAM:** CLI-вызовы выгружают модель сразу (`keep_alive=0`), а чат в виджете держит активную модель тёплой **2 минуты** (`keep_alive_s=120`) и автоматически выгружает предыдущую модель при переключении.

### Использование CLI и MCP-сервера

Укажите Tailscale/LAN адрес сервера через `LAPTOP_LLM_HOSTS`:

```bash
export LAPTOP_LLM_HOSTS="user@100.x.y.z,user@192.168.1.100"

# Быстрое сжатие логов или текста (qwen3.5:4b)
cat server.log | ./scripts/laptop_llm.py --fast "Найди причину ошибки в 3 пунктах"

# Генерация кода и тестов (qwen3.5:9b)
./scripts/laptop_llm.py --code "Напиши pytest-тест для /health"

# Qwen4-35B-A3B без цензуры (llama.cpp)
./scripts/laptop_llm.py --uncensored "Твой запрос"

# Живая телеметрия (CPU %, температура, кулер, RAM, NVMe, пинг)
./scripts/laptop_llm.py --status

# Запуск в режиме MCP-сервера (stdio JSON-RPC 2.0)
./scripts/laptop_llm.py --mcp
```

Для докачки `Qwen4-35B-A3B-abliterated` (`UD-IQ2_XS`) на самом сервере используйте [`scripts/download_qwen4.py`](scripts/download_qwen4.py).

### Нативный виджет в строке меню macOS (рядом с чёлкой)

Сборка и запуск нативного приложения на AppKit + SwiftUI ([`macos/LaptopLLMBar.swift`](macos/LaptopLLMBar.swift)):

```bash
export LAPTOP_LLM_HOSTS="user@100.x.y.z,user@192.168.1.100"
./macos/build_and_run.sh
```

Возможности `LaptopLLMBar.app`:
* **Открытие по наведению** на капсулу в верхней панели macOS (с перетаскиванием по горизонтали и кнопкой закрепления `📌`).
* **Живая телеметрия:** загрузка CPU (`%`), температура (`°C`) и обороты кулера, RAM, NVMe и пинг (`Tailscale` / `LAN`).
* **Полноценный чат с контекстом:** выбор одной из 3 моделей + `Think`, отправка по `Enter` (`Shift+Enter` — перенос строки), **«Новый чат»** и **«Запомнить контекст»** (сжимает ключевые факты в долговременную память `~/Library/Application Support/LaptopLLMBar/memory.txt`, которая подставляется во все новые чаты).

---

## Структура репозитория
- [`configs/laptop-server-lid.conf`](configs/laptop-server-lid.conf) — запрет сна при закрытии крышки.
- [`systemd/app-server.service.example`](systemd/app-server.service.example) — юнит для Python/FastAPI-сервера.
- [`systemd/cloudflared-tunnel.service.example`](systemd/cloudflared-tunnel.service.example) — юнит для Cloudflare Tunnel (по `--protocol http2`).
- [`systemd/lid-backlight.service.example`](systemd/lid-backlight.service.example) — автоотключение подсветки экрана при закрытии крышки.
- [`scripts/lid-backlight.sh`](scripts/lid-backlight.sh) — скрипт слежения за крышкой и подсветкой.
- [`scripts/setup-headless-laptop.sh`](scripts/setup-headless-laptop.sh) — базовая автонастройка headless-сервера.
- [`scripts/backup-sqlite.sh`](scripts/backup-sqlite.sh) — горячий бэкап базы SQLite с ротацией 14 дней.
- [`scripts/tunnel-url.sh`](scripts/tunnel-url.sh) — вывод текущего адреса `trycloudflare.com`.
- [`scripts/deploy-monitoring.sh.example`](scripts/deploy-monitoring.sh.example) — шаблон деплоя и проверки состояния ноутбука по SSH.
- [`scripts/laptop_llm.py`](scripts/laptop_llm.py) — SSH-мост и MCP-сервер для `Ollama` и `llama.cpp` (`Qwen4-35B-A3B`).
- [`scripts/download_qwen4.py`](scripts/download_qwen4.py) — многопоточный загрузчик с докачкой для `Qwen4-35B-A3B-abliterated-UD-IQ2_XS`.
- [`macos/LaptopLLMBar.swift`](macos/LaptopLLMBar.swift), [`macos/Info.plist`](macos/Info.plist), [`macos/build_and_run.sh`](macos/build_and_run.sh) — нативный виджет в верхнюю панель macOS.
- [`.agents/skills/laptop-llm/SKILL.md`](.agents/skills/laptop-llm/SKILL.md) — skill-инструкция для агента.
