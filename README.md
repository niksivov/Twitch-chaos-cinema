# My Movie — веб-версия

Онлайн-версия игры «My Movie»: Godot Web-клиент и игровой сервер на FastAPI + WebSocket.
Игроки заходят с разных устройств по 4-символьному коду комнаты без регистрации.

## Что лежит в репозитории

| Путь | Назначение |
|---|---|
| `web_build/` | собранный Godot Web-экспорт (single-threaded, WebGL2); раздаётся сервером |
| `server/` | сервер: комнаты в памяти, правила и таймеры, протокол `/ws`, `/healthz`, тесты |
| `actors.json`, `films.json` | каталоги актёров и фильмов, которые использует сервер |
| `render.yaml` | Blueprint для деплоя на Render |
| `.gitignore` | в репозиторий не попадают локальные исходники Godot, фото/постеры, Excel и видео |

## Локальный запуск

```powershell
python -m venv .venv
.venv\Scripts\pip install -r server/requirements.txt
.venv\Scripts\python -m uvicorn server.app:app --host 127.0.0.1 --port 8000
```

Открой в браузере `http://127.0.0.1:8000/` — сервер отдаст игру из `web_build/`.
Проверка состояния: `GET /healthz`.

## Деплой на Render

1. В Render: **New → Blueprint**, подключить этот репозиторий и применить настройки.
2. `render.yaml` уже задаёт: Python 3.12, free-план, `pip install -r server/requirements.txt`,
   запуск `uvicorn server.app:app --host 0.0.0.0 --port $PORT`, health check `/healthz`.
3. После деплоя игра доступна на `https://<имя-сервиса>.onrender.com/`; клиент сам
   подключается к `wss://<домен>/ws`.

Особенности бесплатного плана: сервис засыпает после простоя, а комнаты и партии хранятся
в памяти одного процесса. После пробуждения или рестарта старые комнаты пропадают, и
клиент показывает «Сессия истекла» с возвратом на экран регистрации. Поэтому сервис
всегда запускается в один инстанс и один рабочий процесс.

## Тесты сервера

```powershell
python -m unittest discover -s server.tests -t .
```
