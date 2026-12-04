# План реализации: BPM-конвейер заявок (учебная задача)

## 0. Постановка

Приложение принимает анкету клиента и проводит её по цепочке состояний (walker), вызывая мок-сервисы.
Всё работает в Docker, стек: FastAPI, Postgres, RabbitMQ, S3-совместимое хранилище.

Цепочка состояний:

```
start_application
  → download_state
  → get_data_state
  → bank_information_state
  → scoring_state
  → bank_result_state
  → approval_state | decline_state
  → (любой сбой) timeout_decline_state
```

Сервисы (моки):

1. `client_service` — клиент, отправляет POST с анкетой
2. `download_service` — скачивает файлы по `file_id`, кладёт к себе в хранилище, отдаёт ссылки
3. `data_proxy_service` — хранит данные клиента, формирует UUID на основе ФИО
4. `scoring_service` — считает Decision (APPROVAL / REJECT)
5. `bank_service` — принимает уведомление и итоговый отчёт

Входной контракт:

```json
{
  "client_id": 1,
  "first_name": "Ivan",
  "last_name": "Ivanov",
  "second_name": "Ivanovich",
  "age": 30,
  "amount": 100000,
  "requested_amount": 500000,
  "files": ["file_id_1", "file_id_2"]
}
```

База данных (по ТЗ):

- `walkers`: `id`, `memory` (json), `created_at`, `current_state`
- `events`: `id`, `app_id`, `direction` (запрос/ответ), `event_date`, `data` (json)

---

## 1. Фактическое состояние машины

| Проверка | Результат |
|---|---|
| ОС | Windows 10 Pro 22H2, build **19045** |
| Железо | 32 ГБ RAM, 6 vCPU, 489 ГБ свободно на C: |
| Права | сессия запущена от администратора |
| WSL | фичи `Microsoft-Windows-Subsystem-Linux` и `VirtualMachinePlatform` — **Disabled**; `wsl --list` печатает usage → WSL не работает |
| Docker | не установлен (`docker` не найден) |
| Репозиторий | пустой: `README.md` (11 байт), пустой `.gitignore`, 1 коммит |
| Виртуализация | VT-x включён, гипервизор присутствует — WSL2/Hyper-V поднимутся |

Вывод: «апгрейд до WSL2» — это установка с нуля + перезагрузка.

---

## 2. Макро-этапы

### Этап 0. Инструменты (≈0.5–1 день)

**0.1 OpenCode + бесплатная модель**

- В TUI: `/connect` → **OpenCode** → вход по аккаунту; затем `/models` → взять free-модель,
  например `opencode/deepseek-v4.1-flash-free`.
  Бесплатные сейчас: Big Pickle, DeepSeek V4.1 Flash Free, MiMo-V2.6-Flash Free,
  Nemotron 3.5 Lightning/Super VL Free, Tidepool/Seaglass/Iceman Alpha Free, Flint 40B Free, Hy4 flash Free.
- Зафиксировать в `opencode.jsonc`: `model`, `default_agent`, `permissions`
  (запрет `git push` и чтения `.env`).
- Добавить `AGENTS.md` с правилами проекта (стек, структура, «сервисы только в Docker»).
- Опционально: сабагент `reviewer` (read-only) для ревью перед коммитом.

**0.2 WSL2**

```powershell
dism /online /enable-feature /featurename:Microsoft-Windows-Subsystem-Linux /all /norestart
dism /online /enable-feature /featurename:VirtualMachinePlatform /all /norestart
# перезагрузка
wsl --update
wsl --set-default-version 2
wsl --install -d Ubuntu-24.04
```

Проверка: `wsl -l -v` → `VERSION 2`. Если Store-вариант не поставится — `wsl --install --web-download`.

**0.3 Docker Desktop**

- `winget install Docker.DockerDesktop`, backend = **WSL2**, включить integration с Ubuntu-24.04,
  `~/.wslconfig`: 8–12 ГБ RAM / 4 CPU.
- Проверка: `docker run --rm hello-world`, `docker compose version`.
- План Б: если свежий Docker Desktop на 19045 заупрямится — поставить **Docker Engine прямо в Ubuntu (WSL2)**
  и работать оттуда; для учебной задачи этого достаточно.

**Готово, когда:** `wsl -l -v` = v2, `docker ps` работает, агент отвечает на free-модели.

---

### Этап 1. Скелет монорепо + инфраструктура (≈1 день)

```
bpm_learn/
  compose.yaml            # postgres, rabbitmq, minio, minio-init
  .env.example
  contracts/              # общие pydantic-схемы (устанавливается как пакет)
  services/
    orchestrator/         # walker-движок (ядро)
    client_service/       # мок клиента
    download_service/
    data_proxy_service/
    scoring_service/
    bank_service/
  infra/initdb/           # создание БД по сервисам
  scripts/                # demo.ps1, reset.ps1
  docs/                   # ADR, схема конвейера
```

- `compose.yaml`: `postgres:16`, `rabbitmq:3-management`, `minio` + console,
  init-контейнер создаёт bucket.
- Healthcheck'и у всех инфра-контейнеров, `depends_on: condition: service_healthy`.
- **Готово, когда:** `docker compose up -d` → всё healthy, MinIO console и RabbitMQ UI открываются.

### Этап 2. Контракты и данные (≈0.5 дня)

- `contracts/`: `ApplicationIn`, `FileRef`, `DownloadResult`, `ClientIdentity` (uuid),
  `BankNotification`, `ScoringRequest` / `Decision`, `BankReport`, единый формат ошибки.
- Таблицы по ТЗ:
  - `walkers(id, memory jsonb, created_at, current_state)`
  - `events(id, app_id → walkers.id, direction, event_date, data jsonb)`
- Расширения (обсуждаемо): `updated_at`, `attempt`, `deadline_at` — либо всё это в `memory`,
  чтобы не менять ТЗ.
- Alembic-миграции; отдельная БД на сервис в одном инстансе Postgres.

### Этап 3. Ядро — walker/оркестратор (≈2–3 дня)

- Реестр состояний:
  `start → download → get_data → bank_information → scoring → bank_result → approval | decline`,
  плюс `timeout_decline`.
- Таблица переходов данными, а не `if/else`: каждое состояние знает `on_success` и `on_failure`.
- `POST /applications` (ручка из ТЗ) → создаёт walker в `start`, пишет событие.
- Воркер: берёт готовые walker'ы (`SELECT … FOR UPDATE SKIP LOCKED`), выполняет текущий стейт,
  пишет `events` в обе стороны, двигает `current_state`.
  Промежуточные результаты (urls, uuid, decision) кладёт в `memory` — это даёт возобновляемость.
- Ретраи + дедлайн на стейт; по исчерпании — `timeout_decline`.
- `GET /applications/{id}` → статус + история событий.
- **Готово, когда:** цепочка проходит на фейковых handler'ах, есть юнит-тесты на переходы и на отказ.

### Этап 4. Мок-сервисы (≈2–3 дня, по одному)

Каждый: FastAPI + Dockerfile + тест + короткий README.

| Сервис | Логика |
|---|---|
| `download_service` | принимает `file_ids`, «скачивает» (генерит заглушки), кладёт в MinIO/S3, возвращает ссылки |
| `data_proxy_service` | `uuid5(NAMESPACE, нормализованное ФИО)` — детерминированный UUID, хранит маппинг |
| `scoring_service` | `ratio = amount / requested`; `ratio < 0.1` → `REJECT`, иначе `APPROVAL`; файлы игнорирует |
| `bank_service` | принимает уведомление и итоговый отчёт, складывает в свою БД, отдаёт `GET /reports` |
| `client_service` | симулятор: POST анкеты, polling статуса, печать результата |

### Этап 5. Склейка и e2e (≈1–2 дня)

- HTTP-клиенты оркестратора: таймауты, 1–2 ретрая, понятные ошибки.
- Три сценария: happy path (`APPROVAL`), decline (`REJECT`), падение сервиса → `timeout_decline`.
- `scripts/demo.ps1`: поднять compose, прогнать сценарий, распечатать таблицу `events`.
- **Готово, когда:** один скрипт показывает весь конвейер по шагам.

### Этап 6. Качество и сдача (≈1 день)

- Логи с `walker_id` / `request_id` во всех сервисах, `/health` у каждого.
- `README.md`: mermaid-диаграмма последовательности, описание стейтов, как запустить.
- 1–2 ADR: почему MinIO вместо Swift, почему оркестратор-driven, почему sync REST + Rabbit.
- Итоговый прогон «с нуля»: `git clone` → `docker compose up` → demo.

**Итого:** ~8–12 рабочих дней в спокойном темпе; этап 0 — самый блокирующий из-за перезагрузок.

---

## 3. Ключевые решения (требуют подтверждения)

1. **Хранилище файлов:** MinIO (S3-совместимо, один контейнер).
   OpenStack Swift в Docker — proxy + gatekeeper + кольцо, для учебной задачи сильно дороже.
   В контракте оставляем поле `storage_url`, чтобы при требовании «именно Swift» подменить реализацию.
2. **Оркестрация:** оркестратор вызывает сервисы синхронно по HTTP, RabbitMQ — для
   (а) асинхронного запуска walker'а и (б) доменных событий/аудита.
   Вариант «каждый стейт — отдельный консьюмер Rabbit» эффектнее, но отладка в разы тяжелее;
   шов для перехода оставляем.
3. **БД:** один Postgres, отдельная база на сервис (не общая схема) — ближе к микросервисам
   без пяти инстансов.
4. **Формула скоринга:** `amount / requested < 0.1 → REJECT`
   (т.е. просят больше 10 доходов).
5. **Служебные поля:** схему из ТЗ оставить как есть, `deadline_at` / `attempt` — в `memory`.
   Альтернатива — добавить колонки.
6. **Файлы:** клиент присылает фейковые `file_id`, `download_service` сам генерит содержимое.
   Альтернатива — реальный бакет-источник.

---

## 4. Риски и подводные камни

- Windows 10 22H2 (19045) — на границе поддержки Docker Desktop; при проблемах — Docker Engine в WSL2.
- WSL2 требует обе фичи + перезагрузку; без `VirtualMachinePlatform` версия останется 1.
- Docker Desktop лицензия: бесплатен для личного использования и малых организаций.
- RabbitMQ management-плагин включён в образ `-management`.
- Swift «по-настоящему» в Docker — отдельный проект; выносить в отдельный этап, не в MVP.
- `uuid5` от ФИО даёт коллизии для полных тёзок — по ТЗ это допустимо, фиксируем в ADR.
