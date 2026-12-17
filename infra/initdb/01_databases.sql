-- Первичная настройка Postgres.
--
-- ВАЖНО: этот файл выполняется ТОЛЬКО при первом старте на пустом томе
-- (каталог /var/lib/postgresql/data пуст). Если изменить файл и перезапустить
-- контейнер, изменения НЕ применятся. Нужно `docker compose down -v` (удалит
-- данные) или выполнить SQL вручную.
--
-- Изменения схемы в дальнейшем делаются миграциями (Alembic), а не здесь.

-- Одна база на сервис: сервисы не читают чужие таблицы напрямую.
CREATE DATABASE orchestrator;
CREATE DATABASE download;
CREATE DATABASE data_proxy;
CREATE DATABASE scoring;
CREATE DATABASE bank;
