# Changelog

## v1.3.17 — wireproxy runs without root (warpwp 1.3.17, native 1.2.14)

- `wireproxy.service` no longer runs as root. On systemd 247 and later the
  unit uses `DynamicUser` and `LoadCredential`, as the unit shipped with
  wireproxy does, plus the usual sandboxing (`ProtectSystem=strict`, no
  capabilities, a system call filter). `proxy.conf` stays `root 0600`: systemd
  hands the service a copy at every start, so changing the endpoint and
  restarting works as before. `systemd-analyze security` goes from 9.6 to 1.3.
- A SOCKS5 port below 1024 keeps `CAP_NET_BIND_SERVICE` and gives up the
  private user namespace, in which such a port cannot be bound.
- When the sandboxed unit does not start on a server (an old kernel, a
  security profile, a binary in a home directory), the install writes the
  previous unit and says so. An older systemd gets the previous unit unchanged.
- An installed server gets the new unit at its next `warpwp --install`;
  `--check` writes a unit only when there is none.

## v1.3.16 — locks of killed runs, a verified wireproxy download (warpwp 1.3.16, native 1.2.13)

- A probe `wireproxy` inherited the descriptors of the check lock and of the
  native lock. When it outlived its check (the check and its probe subshells
  killed with `SIGKILL`, by name or as a group), it kept both locks and every
  scheduled run was refused before it started, with nothing in the log. Probe
  instances now start without inherited descriptors, new scheduler entries use
  `flock -n -o`, and the run that takes the lock first removes what a killed
  run left behind: its probe processes and its temporary directory, which
  holds copies of the private key.
- Lock files moved from `/var/lock` to `/var/lib/warpwp`, a directory of root
  alone. On Debian and Ubuntu `/var/lock` is `/run/lock` with mode 1777: root
  cannot open a lock file that any local user created there first, so the
  check never ran. `--check` rewrites the lock path in the cron entry and the
  timer unit written by older versions once; the rest of the line stays.
  Removal deletes the new directory.
- `wireproxy` is downloaded at a pinned version (v1.1.3) and checked against
  its SHA-256 before it is unpacked. An interrupted download used to be
  unpacked as far as it went, the truncated binary was installed, and later
  runs took it for a working one. A binary that does not start is reinstalled.
  The GitHub API is no longer asked for the latest release, and the Go
  fallback builds the same pinned version.
- The exit handler runs every rollback: a failed one used to skip the others,
  leave the temporary directory behind and replace the exit code.
- Account fields from the Cloudflare API are checked for their format before
  they go into the configs: a value with line breaks could add lines to
  `proxy.conf`.

## v1.3.15 — a lossy tunnel is restarted (warpwp 1.3.15, native 1.2.12)

- A tunnel can answer `warp=on` and still lose a good share of requests, which
  the check did not see. After a successful check it now sends up to 10
  requests with a 5 second limit; when 3 of them fail on two checks in a row,
  `wireproxy` is restarted, which gives the tunnel a new source port. The
  endpoint stays. At most once an hour, and not for 6 hours when the loss
  survived the restart.

## v1.3.14 — a recovered tunnel is left alone (warpwp 1.3.14, native 1.2.11)

- A repair no longer moves a tunnel that came back by itself while the
  candidates were being probed: the endpoint stays and `wireproxy` is not
  restarted. Only after a one-off outage: an endpoint that answered in the race
  but worse than the winner is replaced, and so is one that fails again within
  6 hours, so a flapping one does not stay forever.
- The hour before IPv6 is tried again is counted from the failed probe, not
  from the last change of `proxy.conf`: every endpoint switch used to start the
  hour over, keeping names on IPv4 for much longer.
- Removal also deletes the two new state files in `/etc/wireguard`.

## v1.3.13 — faster endpoint repair, raced in parallel (warpwp 1.3.13, native 1.2.10)

- The scheduled check runs every 2 minutes instead of every 10. The next
  `--check` rewrites the default cron line of older installs, once; a schedule of
  your own and an existing systemd timer stay (`warpwp --install-timer 2`).
- A repair probes candidates at the same time, each through its own temporary
  wireproxy (up to 8 at once, fewer where memory is short), instead of one after
  another. The first two waves are probed in full (16 candidates at 8 at once:
  current, three best cached, known ones, six random).
- A repair keeps the current endpoint unless another one lost fewer probes, so a
  tunnel that recovered is neither moved nor restarted.
- A repair where nothing answers no longer marks every endpoint as bad: with the
  shorter interval, a few minutes without network would have excluded them all
  for a day.
- A manual scan, an install and removal wait up to two minutes for a running
  check instead of giving up.
- IPv6 that keeps failing through the tunnel is tried again once an hour, not on
  every check.
- A short interruption no longer restarts the proxy through the IPv4 fall-back:
  names move to IPv4 only while IPv4 itself answers, and nothing is restarted
  when the site already opens again.
- Removal waits for a running check before it touches the scheduler, so a
  refused removal leaves the health check in place.
- Four more WARP ranges (188.114.100-103) are scanned.
- `install-warp-check.sh` installed the v1.3.9 script; it installs this release.

## v1.3.12 — IPv6 through wireproxy (warpwp 1.3.12, native 1.2.9)

- wireproxy reads only the first `Address` line, and the IPv4 and IPv6 addresses
  were written on two, so the proxy never had IPv6. New configs put both on one
  line, and `--check` merges the two lines in installed ones.
- wireproxy takes one address per name and does not fall back to IPv4, so the
  install and every `--check` decide which family names use: IPv6 while it answers
  through the tunnel, otherwise IPv4 (a marked `[Resolve]` section, removed once
  IPv6 answers again). A `[Resolve]` section of your own is left alone.
- A site that does not open while names use IPv6 moves them to IPv4 before any
  endpoint change. IPv6 is then not tried again for an hour.
- Endpoints are judged over IPv4, as before. A healthy check also asks for IPv4
  explicitly and logs a warning when it does not answer.

## v1.3.11 — Stop holds during a check (warpwp 1.3.11, native 1.2.8)

- A service switched off while `--check` or a repair scan is running stays off:
  the check no longer restarts it when it applies or rolls back an endpoint.

## v1.3.10 — endpoint repair that sticks (warpwp 1.3.10, native 1.2.7)

- `--check` (cron, timer, `warpwp --check/--quick-scan/--deep-scan`) kept the
  new endpoint only until it exited: since v1.3.8 the run opened the install
  transaction and never committed it, so the dead endpoint was restored while
  the run still reported success.
- The final check retries before giving up on a freshly selected endpoint.
- A wireproxy service switched off with `systemctl disable --now` stays off;
  `--check` no longer starts it again.
- The printed Xray outbounds use the current format (flat SOCKS settings and
  `sockopt.dialerProxy`); recent Xray refuses to start with the old one.
- `--host 0.0.0.0` / `--host [::]` no longer fails the install, and warns that
  the SOCKS5 port has no password.
- Reinstalling keeps a systemd timer scheduler instead of switching to cron.
- A failed menu action returns to the menu instead of closing the manager.
- The routing guard is silent when it has nothing to report.
- wireproxy moved to `windtf/wireproxy`: updated the release URL and the
  `go install` fallback, which failed under the old module path.
- The generated `wireproxy.service` is world-readable, as systemd expects.

## v1.3.9 — remaining P2 audit fixes (warpwp 1.3.9, native 1.2.6)

- ARMv7 installs now select the exact `wireproxy_linux_arm` release asset and
  can no longer match `arm64` by a broad substring.
- The standalone cron installer uses the shared administrative lock, writes
  cron atomically, and restores cron/timer files plus their prior systemd
  enabled/active states when installation fails.
- Go SOCKS5 sessions now have bounded handshake, dial, and idle waits and are
  canceled during daemon shutdown without imposing a fixed lifetime on active
  long-lived connections.
- NFQUEUE is limited to marked sockets from this WARP daemon, WARP address
  ranges, and WARP ports. Generated nfqws packets are excluded by an explicit
  desync mark, and custom mark overrides are checked for compatibility.
- Invalid or excessive numeric Go flags are rejected before tunnel allocation,
  ticker creation, or NFQUEUE setup.

## v1.3.8 — audit hardening (warpwp 1.3.8, native 1.2.5)

- The signed Bash update path now fails closed in every caller context: a bad
  signature, hash, syntax check, lock, staging, or backup stops before either
  installed script changes. Incomplete rollback keeps recovery copies.
- Registration and complete native installation are transactional. Failed
  backup, configuration, service restart, scan, or final check restores the
  previous account, keys, configs, endpoint cache, unit, and service state.
- Automatic routing cleanup no longer touches table `51820` or `lookup 51820`:
  those may belong to a separate WireGuard tunnel. Explicit `--fix-routing
  --force` is required for the legacy system-WARP cleanup.
- The standalone cron installer now verifies the same signed manifest as the
  manager. README bootstrap and Go update commands stop on verification errors;
  the Go update ships and installs the matching release unit, restarts it, and
  rolls back on failure.
- Go prototype: rescans are serialized; retired tunnels wait for their active
  SOCKS sessions; relay keeps TCP half-closes; account files are atomically
  saved with 0600 permissions; registration is bounded and cancellable; and
  nfqws cleanup runs on startup failures.

## v1.3.7 — warpwp 1.3.7, warp-wireproxy-native.sh 1.2.4

- Перебор кандидатов в `select_best_endpoint_native`/`select_best_endpoint_warpscout`
  проверял каждый endpoint прямо на боевом `wireproxy.service`: `set_endpoint`
  + `systemctl restart wireproxy` на каждого кандидата. Даже после v1.3.6
  (которая убрала ложные срабатывания) настоящий rescan — реальная деградация
  endpoint'а или первая установка — всё ещё рвал активные SOCKS5-соединения
  на всё время перебора, до `--scan-count` рестартов подряд.
- Кандидаты теперь тестируются на одноразовом теневом инстансе wireproxy:
  свой конфиг во временном каталоге, свой локальный порт, обычный
  background-процесс без `systemctl`. Боевой сервис во время перебора не
  трогается вообще; `apply_best_line` переключает и перезапускает его ровно
  один раз, когда победитель уже найден.
- `restore_scan_original` больше не делает лишний restart, если endpoint и
  так не менялся — актуально почти всегда, поскольку перебор больше не
  трогает боевой конфиг.
- Существующим установкам переустанавливать cron/timer не нужно: CLI-флаги
  не менялись, новое поведение приходит вместе с обновлением бинарника
  `warp-wireproxy-native.sh`.
- Добавлен регрессионный тест: во время перебора кандидатов боевые
  `restart_wireproxy`/`set_endpoint` не вызываются ни разу, а `apply_best_line`
  вызывает их ровно по одному разу.

## v1.3.6 — warpwp 1.3.6, warp-wireproxy-native.sh 1.2.3

- Плановый `--check` из cron/systemd timer считал WARP мёртвым по единственному
  HTTP-запросу через SOCKS5 без повторной попытки. Одна случайная заминка
  (потеря пакета, медленный DNS через WARP) запускала полный перебор
  endpoint'ов, а `ENOUGH_GOOD=3` заставлял делать минимум 3-4 `systemctl
  restart wireproxy` подряд, даже когда текущий endpoint был полностью
  исправен — на проде это выглядело как периодические обрывы всех активных
  SOCKS5-соединений каждые несколько десятков минут.
- `quick_warp_check` теперь повторяет проверку (`--enough-good`-независимо,
  по умолчанию 2 попытки с паузой 2с) перед тем как признать WARP мёртвым.
- Cron и systemd timer теперь запускают native-скрипт с `--enough-good 1`:
  плановый ремонт останавливается на первом рабочем endpoint'е вместо трёх.
  Существующие установки должны переустановить scheduler (`warpwp
  --install-cron` или `--install-timer`), чтобы обновить сохранённую команду.
- `select_best_endpoint_native` больше не делает лишний финальный restart
  wireproxy, если победителем оказался endpoint, который был протестирован
  последним и уже активен (тот же приём, что уже использовался в WARPSCOUT-
  сканере).

## v1.3.5 — simplified interactive menu

- Из меню убраны малоиспользуемые пункты zapret4rocket и два WireGuard→JSON помощника; оставшиеся пункты перенумерованы с 13 по 20.
- CLI-команды `--zapret`, `--wg-paste` и `--wg-json` сохранены для обратной совместимости.

## v1.3.4 — signed release updates

- `warpwp --update` и автоматическое обновление перед `--install` получают scripts только из GitHub Release конкретного тега, а не из ветки `main`.
- В release добавляются `SHA256SUMS` и подписанный OpenSSH manifest `SHA256SUMS.sig`; перед заменой файлов manager проверяет подпись встроенным публичным ключом, SHA-256 и `bash -n`.
- Добавлен workflow публикации: при push тега он запускает все проверки, собирает assets, подписывает manifest закрытым ключом из GitHub Actions secret `WARPWP_RELEASE_SIGNING_KEY` и создаёт GitHub Release.
- Добавлены unit-тесты подписи manifest, детектирования подмены и парного обновления из подписанного release.

## v1.3.3 — warpwp 1.3.3, warp-wireproxy-native.sh 1.2.2

- Исправлено безопасное обновление: manager и native-скрипт сначала скачиваются и проходят `bash -n`, затем заменяются одной парой с откатом при ошибке. Установленные файлы имеют режим `0755`.
- Native-сканер теперь использует непредсказуемый закрытый временный каталог и собственный `flock`; регистрация WARP и смена endpoint выполняются транзакционно. При ошибке или прерывании возвращается прежний endpoint, а рабочие ключи не перезаписываются невалидным API-ответом.
- `--check` сначала проверяет установленный wireproxy и SOCKS5, не меняя системную маршрутизацию. Проверки Cloudflare требуют успешный `curl`, HTTP 200 и точное `warp=on`.
- Исправлены валидация параметров сканирования, портов, custom endpoint'ов и WireGuard→JSON; конвертер отклоняет нечисловые значения и несколько `[Peer]`.
- Cron и systemd timer теперь проверяют, что scheduler действительно запущен, взаимоисключают друг друга, корректно показываются в `--scheduler-status`/`--status-json`; добавлена ротация логов.
- Диагностика и Xray-подсказки берут фактический `BindAddress` из `proxy.conf`; routing guard очищает IPv4/IPv6 правила с числовой и именованной таблицей `warp`.
- Безопасное удаление и PURGE ждут активные проверки, не трогают `/root/menu.sh` и не удаляют файлы, принадлежащие пакетам.
- Добавлены регрессионные тесты для manager и native scanner.

## v1.3.2 — warpwp 1.3.2, warp-wireproxy-native.sh 1.2.1

- Исправлено: после пункта «Обновить локальные скрипты» меню перезапускается из нового `/usr/local/bin/warpwp`, поэтому сразу показывает новую версию, а не версию старого процесса.
- Встроенные ссылки загрузки переведены с прежнего имени аккаунта `Kuzz007` на `kuzzrus`.

## v1.3.1 — warpwp 1.3.1, warp-wireproxy-native.sh 1.2.1

- Исправлено: `--check` больше не перезапускает здоровый `wireproxy` при каждом запуске cron/systemd timer. Перезапуск остаётся только для неактивного сервиса или отсутствующего SOCKS5-порта.

Версии `warpwp` и `warp-wireproxy-native.sh` нумеруются раздельно, теги
репозитория идут по версии менеджера.

## v1.3.0 — warpwp 1.3.0, warp-wireproxy-native.sh 1.2.0

### Добавлено

- Policy выбора endpoint по Cloudflare colo и выходной стране:
  `--node`, `--avoid-node`, `--country`, `--avoid-country` и
  `--policy-mode prefer|strict`.
- Проверка стабильности нового endpoint серией запросов. В good-cache теперь
  сохраняются probe loss, stable-флаг и scanner; поля остаются совместимыми со старым
  пятиколоночным форматом.
- Опциональный WARPSCOUT scanner: `--scanner native|warpscout|auto` и команда
  `warpwp --warpscout-scan`. Временный account строится из существующего WARP
  account, а найденный endpoint повторно проверяется через `wireproxy`.
- Объект `selection` в `warpwp --status-json` с метриками последнего выбора.

### Изменено

- Native scanner ранжирует стабильные endpoint'ы сначала по probe loss, затем по
  среднему `time_total`.
- Аргументы после `warpwp --check`, `--quick-scan` и `--deep-scan` передаются в
  native-скрипт, поэтому policy и scanner можно выбирать из основного CLI.

## v1.2.2 — warpwp 1.2.2, warp-wireproxy-native.sh 1.1.6

### Исправлено

- `warpwp --install-timer 15` игнорировал аргумент. Интервал читался из `$1`
  только когда stdin не терминал, поэтому из обычной сессии аргумент молча
  выбрасывался и значение всё равно спрашивалось промптом.
- Некорректный интервал ломал unit-файл таймера. `log`/`ok`/`warn` писали в
  stdout, а вызов обёрнут в `minutes="$(ask_timer_minutes ...)"`, поэтому текст
  предупреждения вместе с ANSI-кодами уезжал в `OnUnitActiveSec=` и
  `TIMER_MINUTES=`. Вся диагностика переведена в stderr.
- Выбор лучшего endpoint зависел от локали. `sort -n` по `time_total` в локали
  с запятой как десятичным разделителем схлопывал `0.523` в `0`, и «лучший»
  выбирался фактически случайно. Числовые сортировки и `curl -w` зафиксированы
  на `LC_ALL=C`.
- `--purge` делал `rm -rf /etc/wireguard` и уносил посторонние конфиги вроде
  `wg0.conf`. Теперь и `--purge`, и `--remove` удаляют только файлы проекта, а
  каталог сносят лишь если он стал пустым.
- Перебор endpoint'ов при полном провале оставлял в `proxy.conf` последний
  проверенный случайный адрес. Теперь возвращается тот, что стоял до
  сканирования.
- `quick_warp_check` писал в good-кэш нулевое время, из-за чего любой успешный
  quick-check прибивал текущий endpoint к вершине кэша и порядок в нём
  переставал что-либо значить. Пишется измеренное время ответа.

### Изменено

- Перебор endpoint'ов останавливается, как только набрано 3 рабочих, и лучший
  выбирается из них. Раньше проверялись все кандидаты подряд, и `--deep-scan`
  прогонял 150 полных проверок даже когда рабочий нашёлся на первой. Порог
  настраивается: `--enough-good <число>`. Число реально проверенных кандидатов
  пишется в лог.
- Ожидание SOCKS5-порта после рестарта — опрос вместо фиксированного `sleep 2`.
  Таймаут curl при переборе снижен с 15 до 8 секунд, финальная проверка
  сохраняет 15.
- Версия shellcheck закреплена в `.shellcheck-version` и ставится в CI из
  релизов koalaman. Версия из apt дрейфовала вместе с образом раннера, из-за
  чего локальная проверка и CI расходились в наборе правил. `scripts/check.sh`
  предупреждает, если локальная версия отличается от закреплённой.
- Добавлен `.gitattributes` с `eol=lf`: CRLF в shebang ломает запуск на
  Linux-VPS при коммите с Windows-машины.
- Добавлена лицензия MIT.

## Ранее

История до v1.2.2 велась только в git-логе и `TODO.md`.
