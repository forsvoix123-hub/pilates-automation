# Репетиция восстановления HARMONY FAMILY

Проверен архив `harmony-20261201-130307-93caf7e4`. Все пять файлов из манифеста совпадают с SHA‑256. Архив полностью читается PostgreSQL 17.12. Отдельно проверено чтение трёх секций приложения и выборки данных `auth.users` и `auth.identities`. В SQL структуры приложения обнаружены 18 политик, включение RLS для 14 таблиц, 10 триггеров, два внешних ключа на `auth.users` и ограничение пересечений. Проверки выполнялись без подключения к базе и без вывода записей.

## 1. Подготовить цель

- Создайте отдельный закрытый Supabase с совместимой версией PostgreSQL и управляемой схемой Auth. Сверьте project ref в Dashboard. Не используйте исходный проект. Подготовьте сертификат CA цели и реквизиты её Session pooler. До переноса проверьте совместимость колонок `auth.users` и `auth.identities`, отсутствие пользователей в цели и наличие стандартных и необходимых пользовательских ролей по инвентарю. Пароли ролей задаются отдельно.
- В цели включите необходимые расширения по `extensions.csv`, включая `btree_gist`. В SQL Editor цели создайте пустую схему `harmony_private`. Фильтр `pg_restore --schema` не выдал её CREATE SCHEMA при проверке архива. Подготовьте разрешения схемы и безопасные права по умолчанию:

~~~sql
create schema harmony_private;
revoke all on schema harmony_private from public, anon, authenticated;
grant usage on schema harmony_private to authenticated;
alter default privileges in schema public revoke all on tables from anon, authenticated, service_role;
alter default privileges in schema public revoke all on functions from anon, authenticated, service_role;
alter default privileges in schema public revoke all on sequences from anon, authenticated, service_role;
~~~

Выполняйте фазы от имени владельца целевой базы. Права из дампа сохраняются. При наличии других владельцев или схемных ACL сравните их с архивом и восстановите явно. [Инструкция Supabase](https://supabase.com/docs/guides/platform/migrating-within-supabase/backup-restore)

## 2. Восстановить в отдельной базе после согласования

На Windows используйте `scripts/restore-supabase-test.ps1`. Режим `Archive` работает офлайн. `Check` подключается только к подтверждённой цели и выполняет проверки в транзакции только для чтения. `Restore` требует отдельного согласования и подтверждения, что весь архив содержит только синтетические данные. При неизвестном происхождении данных сначала согласуйте обезличенную копию. Скрипт повторяет проверку цели непосредственно в транзакции восстановления.

Из корня репозитория запустите:

~~~powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\restore-supabase-test.ps1 -Mode Archive
$ref = '<Project Ref из harmony-family-test>'
$hostName = '<Host Session pooler из harmony-family-test>'
$ca = '<Путь к сертификату CA тестового проекта>'
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\restore-supabase-test.ps1 -Mode Check -TargetProjectRef $ref -ConfirmProjectRef $ref -DbHost $hostName -RootCertificate $ca
~~~

После отдельного согласования и проверки классификации архива используется та же команда с `-Mode Restore -ConfirmSyntheticData`. Она выполняет все фазы в одной транзакции, подавляет вывод ошибок с данными строк и удаляет временные SQL-файлы. Пароль вводится в скрытом запросе. Пример ниже оставлен для справки по отдельным фазам.

Скрипт исключает из оглавления только три записи настроек прав по умолчанию для управляемой роли `supabase_admin` в схеме `public` (таблицы, функции и последовательности). В целевом Supabase эти настройки остаются под управлением платформы. Права существующих объектов приложения, настройки роли `postgres` из архива, политики RLS, индексы и внешние ключи восстанавливаются. Для репетиции используйте скрипт, поскольку ручной вызов `pg_restore` для всей секции post-data снова попытается применить исходные настройки управляемой роли.

Заполните значения только для целевого проекта. Каждый вызов предложит ввести пароль скрыто. Ошибки PostgreSQL могут содержать значения строк, поэтому в примере их вывод в терминал подавлен. При ошибке остановитесь и разбирайте детали в закрытой среде.

~~~powershell
$restore = 'C:\Users\chees\PostgreSQL17\bin\pg_restore.exe'
$archive = 'C:\Users\chees\HarmonyBackups\harmony-20261201-130307-93caf7e4\database.pgdump'
$targetUser = 'postgres.<TEST_PROJECT_REF>'
if ($targetUser -notmatch '^postgres\.[a-z0-9]+$' -or $targetUser -eq 'postgres.tkhpnqvkecjqqpeukycg') {
    throw 'Укажите пользователя отдельного тестового проекта'
}
$env:PGSSLMODE = 'verify-full'
$env:PGSSLROOTCERT = '<Путь к сертификату CA тестового проекта>'
$target = @('-h','<Хост Session pooler тестового проекта>','-p','5432','-U',$targetUser,
    '-d','postgres','-W','--single-transaction','--exit-on-error','--no-owner')
$app = @('--schema=public','--schema=harmony_private')
function Invoke-RestorePhase {
    param([string]$Name, [string[]]$Selection)
    & $restore @target @Selection $archive 2>$null
    if ($LASTEXITCODE -ne 0) { throw "Остановлено на фазе: $Name" }
    Write-Output "Готово: $Name"
}
Invoke-RestorePhase 'структура приложения' ($app + '--section=pre-data')
Invoke-RestorePhase 'пользователи Auth' @('--data-only','--schema=auth','--table=users')
Invoke-RestorePhase 'идентичности Auth' @('--data-only','--schema=auth','--table=identities')
Invoke-RestorePhase 'данные приложения' ($app + '--section=data')
Invoke-RestorePhase 'ограничения, индексы, триггеры и RLS' ($app + '--section=post-data')
~~~

Не запускайте миграции приложения поверх восстановленной структуры. Каждая фаза атомарна отдельно. При неудаче повторяйте репетицию с чистой целью. Для Auth применяйте выборочный перенос только после проверки совместимости. Дополнительные провайдеры, MFA или шифрованные учётные данные требуют отдельной проверки. Старые сессии не перенесены. [Перенос пользователей Supabase Auth](https://supabase.com/kb/troubleshooting/migrating-auth-users-between-projects)

## 3. Проверить результат и подготовить Preview

После восстановления выполните [сверку данных](supabase/diagnostics/check_restored_data.sql) и [проверку структуры, прав и RLS](supabase/diagnostics/check_preview_readiness.sql) в SQL Editor тестового проекта. Для полной копии этого архива ожидаются 3 аккаунта Auth, 3 идентичности, 6 карточек, 29 броней, 6 абонементов, 21 занятие, 1 назначение администратора и 0 приглашений. Сиротские ссылки и некорректные резервы должны давать 0. Для обезличенной копии сравнивайте со сверкой её собственного источника.

Классификация исходного архива пока не подтверждена. Из трёх аккаунтов Auth два совпадают с известными демонстрационными аккаунтами. Третий связан с карточкой клиента. Три карточки из шести совпадают с UUID из демонстрационного seed. Совпадение UUID не подтверждает происхождение текущих полей карточки или связанных записей. До подтверждения происхождения всего набора используйте только режимы `Archive` и `Check`.

### Временный запуск приложения на тестовой базе

После восстановления откройте **отдельное окно PowerShell**. Для параллельного запуска скопируйте исходники в отдельный каталог, чтобы Next.js использовал собственную папку сборки. Выполните:

~~~powershell
Set-Location 'C:\Users\chees\github\pilates-automation'
$testDir = Join-Path $env:LOCALAPPDATA ('HarmonyFamily-Test-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $testDir | Out-Null
@('app','components','lib','public','proxy.ts','package.json','package-lock.json','tsconfig.json','postcss.config.mjs') |
    Where-Object { Test-Path -LiteralPath $_ } |
    ForEach-Object { Copy-Item -LiteralPath $_ -Destination $testDir -Recurse -ErrorAction Stop }
Set-Location -LiteralPath $testDir
npm.cmd ci
if ($LASTEXITCODE -ne 0) { throw 'Не удалось установить зависимости' }
$env:NEXT_PUBLIC_SUPABASE_URL = 'https://gcyjiyjyymljavvkyufs.supabase.co'
$env:NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY = Read-Host 'Publishable key из harmony-family-test'
if ($env:NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY -notmatch '^sb_publishable_') { throw 'Укажите публичный ключ тестового проекта' }
$env:HARMONY_APP_ORIGIN = 'http://localhost:3001'
npm.cmd run dev -- --hostname 127.0.0.1 --port 3001
~~~

До входа убедитесь, что URL и публичный ключ взяты из одного тестового проекта. Откройте `http://localhost:3001` в отдельном профиле браузера. Переменные процесса имеют приоритет над `.env.local`. После проверки остановите сервер и закройте окно PowerShell. Для обычного запуска откройте новое окно. Файл `.env.local` при этом сохраняется.

1. В цели запустите `supabase/diagnostics/check_preview_readiness.sql`. Сверьте 14 таблиц с RLS, 15 функций, два ограничения расписания и оба запрета прямого UPDATE. Сравните агрегированные количества записей и проверьте, что ссылки `clients.auth_user_id` и `admin_users.user_id` разрешаются в `auth.users`. Успешная установка внешних ключей подтверждает целостность ссылок, а вход в браузере проверяет реальную работу Auth.
2. На закрытой цели настройте отдельно новые API-ключи и адрес проекта, URL-ы Auth, провайдеры, шаблоны, SMTP и ограничения доступа. При использовании отдельно перенесите Storage, Edge Functions, Realtime, интеграции и настройки платформы. Перенос секретов и ключа шифрования выполняйте по инструкции платформы без публикации значений. [Настройки после переноса](https://supabase.com/docs/guides/platform/clone-project)
3. Для Vercel используйте отдельный тестовый проект с синтетическими данными и уникальными учётными данными. После успешной репетиции и согласования коммита и push настройте закрытый Preview по [DEPLOYMENT.md](DEPLOYMENT.md). Задайте `NEXT_PUBLIC_SUPABASE_URL`, `NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY` и `HARMONY_APP_ORIGIN` для этой среды. Проверьте HTTPS, вход администратора, отказ клиенту в CRM, доступ клиента к своим записям и бронирование. Проверка почтовых сценариев остаётся отдельной задачей после настройки SMTP.
