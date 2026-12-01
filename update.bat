@echo off
:: Mirrors update.sh. :provider_from_env and :check_postgres_env (bottom of
:: this file) mirror scripts/compose-provider.sh, which install.sh and
:: update.sh source. Batch cannot source a shell script, so the logic is
:: duplicated here and in install.bat: change scripts/compose-provider.sh and
:: both .bat files together.
::
:: There is one compose file. Plain %COMPOSE% reads .env, where
:: COMPOSE_PROFILES=postgres turns PostgreSQL on and no profile means SQLite.
::
:: Run from the folder this script lives in, even when launched with
:: "Run as administrator" (which starts in C:\Windows\System32).
setlocal DisableDelayedExpansion
cd /d "%~dp0"
setlocal EnableDelayedExpansion

echo ╔══════════════════════════════════════╗
echo ║   BlackVault — Update Script         ║
echo ╚══════════════════════════════════════╝
echo.

:: docker compose (a child of this script) must get the BLACKVAULT_* keys from
:: .env only, never from the parent shell.
set "BLACKVAULT_DATABASE_URL="
set "BLACKVAULT_DB_PROVIDER="
set "BLACKVAULT_POSTGRES_PASSWORD="

:: ── Docker Compose v2.20+ ─────────────────────────────────────
:: docker-compose.yml needs it. Stops before anything is touched (no .env
:: change, no git pull, no rebuild), so the running BlackVault keeps running.
call :require_compose
if not defined COMPOSE goto :compose_too_old

:: ── Migrate .blackvault.env to .env ──────────────────────────
if not exist ".env" if exist ".blackvault.env" (
  echo Migrating .blackvault.env to .env ^(one-time^)...
  copy /Y ".blackvault.env" ".env" >nul
  echo Done. .blackvault.env kept as backup.
  echo.
)

:: ── Check for .env at all ─────────────────────────────────────
if not exist ".env" (
  echo WARNING: No .env file found. BlackVault may not be configured.
  echo    If this is a fresh clone, run install.bat first.
  echo    Continuing with Docker defaults, DATA_DIR=./data ...
  echo.
)

::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::
::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::
::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::
::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::
::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::
::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::
::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::
:: The all-colon lines above are a landing pad. cmd.exe re-reads a running
:: batch file by byte offset. The update.bat shipped before PostgreSQL support
:: runs `git pull` inside an if ( ) block, so once the pull replaces this file
:: it resumes here at byte 2699 (LF checkout) or 2773 (CRLF checkout). Landing
:: mid-line in a line of colons is a silent label, not a stray command. Keep
:: both offsets inside the pad when editing anything above it.

:: ── Database provider ─────────────────────────────────────────
:: Comes from .env only. A missing BLACKVAULT_DB_PROVIDER line means SQLite,
:: and a stray vault.db never switches a PostgreSQL install to SQLite. It only
:: drives the preflight checks: plain %COMPOSE% reads .env itself.
call :provider_from_env
echo Database provider: !DB_PROVIDER!
if /i not "!DB_PROVIDER!"=="sqlite" call :check_postgres_env

:: ── Read DATA_DIR from .env ────────────────────────────────────
call :env_value DATA_DIR
set "ACTIVE_DATA_DIR=!_EV!"
if defined _EV_BAD goto :data_dir_unreadable
if "!DB_PROVIDER!"=="unreadable" goto :provider_unreadable
:: A line :env_value refuses stops this run:
:: nothing pulled, built or moved.
::

:: ── Preflight: verify the database exists ─────────────────────
:: The provider is read again here on purpose. cmd.exe re-reads a running
:: batch file by byte offset, so an older update.bat whose `git pull` just
:: replaced this file resumes partway through it (see the landing pad above),
:: without having run everything above. Keep this call here, before the
:: provider is used.
call :provider_from_env
if not defined ACTIVE_DATA_DIR goto :preflight_done
call :is_dir "!ACTIVE_DATA_DIR!"
if not defined IS_DIR goto :data_dir_missing
if /i "!DB_PROVIDER!"=="sqlite" goto :preflight_sqlite

:: PostgreSQL keeps its cluster in DATA_DIR\postgres. DATA_DIR is never
:: relocated here: moving it would bring up a new, empty database.
call :is_dir "!ACTIVE_DATA_DIR!\postgres"
if defined IS_DIR (
  echo PostgreSQL data verified at: !ACTIVE_DATA_DIR!\postgres
) else (
  echo WARNING: No PostgreSQL data found at: !ACTIVE_DATA_DIR!\postgres
  echo    DATA_DIR in .env is left unchanged. If your data lives elsewhere,
  echo    fix DATA_DIR in .env and re-run update.bat.
)
goto :preflight_done

:preflight_sqlite
set "DB_PATH=!ACTIVE_DATA_DIR!\db\vault.db"
if exist "!DB_PATH!" (
  echo Database verified at: !DB_PATH!
  goto :preflight_done
)
echo WARNING: No database found at expected location:
echo    !DB_PATH!
echo.
call :legacy_data_dir
if errorlevel 1 goto :env_update_failed

:preflight_done
echo.
:: What the preflight above does, in order:
::   - DATA_DIR names a folder that does not exist: :data_dir_missing stops
::     the update before the pull, and .env is not changed. Such a folder
::     is most often a disk or a network share that is not mounted.
::   - PostgreSQL: the cluster is looked for in DATA_DIR\postgres, and
::     DATA_DIR is never changed.
::   - SQLite with no database in DATA_DIR: :legacy_data_dir, near the
::     end of this file, looks in the legacy folders and repoints DATA_DIR
::     only when someone at a console answers yes (default no). With the
::     input redirected nobody is asked and .env is left as it is.
:: The checks are subroutines, and this comment is sized to fit, because
:: the lines from the landing pad through `git pull` have a fixed byte
:: count and line count: an older update.bat resumes this file at the
:: byte just past its own `git pull` line (see below `git pull`).
:: Any edit above `git pull` must keep both counts, which
:: scripts/update-bat-landing-pad.test.ts checks: make this comment
:: shorter or longer by the bytes the edit added or removed, and keep
:: its number of lines the same.
::
::

:: Byte pad (these 2 lines)
call :clear_eol_only_change
:: ── Pull latest code ──────────────────────────────────────────
git rev-parse --git-dir >nul 2>&1
if errorlevel 1 goto :rebuild
echo Pulling latest updates from GitHub...
git pull
if errorlevel 1 (
  echo ERROR: git pull failed. See the output above.
  pause
  exit /b 1
)
echo.
:: The second of the two "byte pad" lines above is a real command
:: (`call :clear_eol_only_change`), sized to keep the byte count.
:: The two-line byte pad above `git pull` is for the e570bd8 update.bat
:: (what develop shipped before this release). It runs `git pull` as a
:: top-level line, so once the pull replaces this file cmd.exe resumes here
:: at the byte just past its own `git pull` line: 7123 (LF checkout) or 7269
:: (CRLF checkout). This file's `git pull` line must end at that same byte,
:: so the resume lands on `if errorlevel 1 (` above and flows on into the
:: prompts below. Keep the bytes between the landing pad and `git pull`
:: unchanged; scripts/update-bat-landing-pad.test.ts checks both offsets.

:: ── Rebuild and restart ───────────────────────────────────────
:rebuild
:: :pull_gate (called just before `git pull`) skips the pull by pointing
:: GIT_DIR at a folder that does not exist; it is put back here, before any
:: other git command.
if defined BV_SKIP_PULL if "!GIT_DIR!"=="!BV_NO_PULL_GIT_DIR!" (
  set "GIT_DIR="
  if defined BV_SAVED_GIT_DIR set "GIT_DIR=!BV_SAVED_GIT_DIR!"
)
set "BV_SKIP_PULL="
:: docker compose must get BLACKVAULT_IMAGE from .env only, never from the
:: console: it is set below only for the pull, build and `up` that need it.
set "BLACKVAULT_IMAGE="

:: ── Options ───────────────────────────────────────────────────
:: --use-images: move this install to the published image (BLACKVAULT_SOURCE=
:: image), then update. Mirrors update.sh. Read here, after the pull, because
:: the lines above `git pull` cannot change; in a git checkout an unknown
:: option therefore stops the update after the pull. A run started over after
:: a line switch gets the same arguments (shift does not change what is
:: passed on to it).
set "USE_IMAGES="
set "BAD_OPTION="
:upd_options
if "%~1"=="" goto :upd_options_done
if "%~1"=="--use-images" (set "USE_IMAGES=1") else if not defined BAD_OPTION set "BAD_OPTION=%~1"
shift
goto :upd_options
:upd_options_done
if defined BAD_OPTION goto :bad_option
:: A git checkout that git can work with. A ZIP install has no .git (the
:: folder may still sit inside some other repository).
set "IS_GIT="
if exist ".git" (
  where git >nul 2>&1 && git rev-parse --is-inside-work-tree >nul 2>&1 && set "IS_GIT=1"
)
:: Image mode pins the image to the checked-out commit, so it needs git.
if defined USE_IMAGES if not defined IS_GIT goto :use_images_refused

:: ── Line and image keys ───────────────────────────────────────
:: BLACKVAULT_LINE (latest | develop; absent = stay on the checked-out
:: branch), BLACKVAULT_SOURCE (image | build; absent = build) and
:: BLACKVAULT_IMAGE (the pinned image, written by this script and
:: install.bat). :pull_gate checked them before the pull and skipped it when
:: one cannot be used, so a stop here leaves the checkout as it was.
set "_UNREAD=BLACKVAULT_LINE"
call :env_value BLACKVAULT_LINE
set "LINE=!_EV!"
if defined _EV_BAD goto :image_key_unreadable
set "_UNREAD=BLACKVAULT_SOURCE"
call :env_value BLACKVAULT_SOURCE
set "OLD_SOURCE=!_EV!"
if defined _EV_BAD goto :image_key_unreadable
set "_UNREAD=BLACKVAULT_IMAGE"
call :env_value BLACKVAULT_IMAGE
set "OLD_IMAGE=!_EV!"
if defined _EV_BAD goto :image_key_unreadable
set "LINE_BRANCH="
if defined LINE call :line_branch LINE
if defined LINE if not defined LINE_BRANCH goto :line_unknown

:: ── The commit this update started from ───────────────────────
:: The "from" of the summary and update-history.log in build mode.
:: :pull_gate recorded HEAD before the pull; a run started over after a line
:: switch gets it in BV_UPDATE_FROM_SHA. An older update.bat that pulled
:: this file ran neither, and its pull left that commit in ORIG_HEAD.
set "FROM_SHA="
if defined BLACKVAULT_UPDATE_REEXEC (
  if defined BV_UPDATE_FROM_SHA set "FROM_SHA=!BV_UPDATE_FROM_SHA!"
) else (
  if defined BV_PULL_FROM_SHA set "FROM_SHA=!BV_PULL_FROM_SHA!"
)
if not defined FROM_SHA if defined IS_GIT for /f "usebackq delims=" %%H in (`git rev-parse -q --verify ORIG_HEAD 2^>nul`) do set "FROM_SHA=%%H"
set "BV_UPDATE_FROM_SHA="
set "BLACKVAULT_UPDATE_REEXEC="

:: ── The line's branch ─────────────────────────────────────────
:: Mirrors update.sh. With BLACKVAULT_LINE set, the checkout follows its
:: branch (latest = master, develop = develop), as origin has it after the
:: pull above. A switch starts the update over from the switched-in
:: update.bat. `git switch` replaces this file, and cmd.exe reads a running
:: batch file by byte offset, so the switch, the run of the switched-in copy
:: and the exit are ONE parenthesised block: cmd.exe reads a block whole
:: before it runs it, so no byte of the replaced file is read after the
:: switch. Nothing is switched when:
::   - HEAD is detached (a commit checked out on purpose);
::   - the branch has no scripts/image-ref.sh yet: it predates image installs
::     (a warning, and the update goes on on the current branch);
::   - the branch is master and does not contain the version that is running
::     (the commit of BLACKVAULT_IMAGE in image mode, else the commit checked
::     out before the pull): the older image would run against a database a
::     newer one may have migrated. The update stops until a promotion brings
::     master up to (or past) that commit;
::   - the checkout has local changes, or the local branch has commits origin
::     does not: the update stops.
if not defined LINE_BRANCH goto :line_done
if not defined IS_GIT goto :line_done
set "CURRENT_BRANCH="
for /f "usebackq delims=" %%B in (`git symbolic-ref -q --short HEAD 2^>nul`) do set "CURRENT_BRANCH=%%B"
if defined CURRENT_BRANCH goto :line_on_branch
echo Note: this checkout is on a detached HEAD; it stays on this commit (line !LINE!).
goto :line_done
:line_on_branch
if "!CURRENT_BRANCH!"=="!LINE_BRANCH!" goto :line_done
call :branch_ready LINE_BRANCH
if not errorlevel 1 goto :line_target
echo WARNING: the !LINE! line is not ready yet: !LINE_BRANCH! has no image installs.
echo          Staying on !CURRENT_BRANCH!.
goto :line_done
:line_target
set "TARGET_REV=!BRANCH_REV!"
:: The running version: the commit in the tag of BLACKVAULT_IMAGE
:: (<calver>-<sha7>), else the commit checked out before the pull.
set "RUNNING_REV="
if "!OLD_SOURCE!"=="image" if defined OLD_IMAGE if "!OLD_IMAGE:~-8,1!"=="-" for /f "usebackq delims=" %%R in (`git rev-parse -q --verify "!OLD_IMAGE:~-7!~0" 2^>nul`) do set "RUNNING_REV=%%R"
if not defined RUNNING_REV set "RUNNING_REV=!FROM_SHA!"
if not defined RUNNING_REV for /f "usebackq delims=" %%R in (`git rev-parse HEAD 2^>nul`) do set "RUNNING_REV=%%R"
if not "!LINE_BRANCH!"=="master" goto :line_clean
git merge-base --is-ancestor "!RUNNING_REV!" "!TARGET_REV!" >nul 2>&1
if errorlevel 1 goto :line_not_promoted
:line_clean
git diff --quiet >nul 2>&1
if errorlevel 1 goto :line_dirty
git diff --cached --quiet >nul 2>&1
if errorlevel 1 goto :line_dirty
set "LOCAL_REV="
for /f "usebackq delims=" %%R in (`git rev-parse -q --verify "refs/heads/!LINE_BRANCH!~0" 2^>nul`) do set "LOCAL_REV=%%R"
if not defined LOCAL_REV goto :line_switch
git merge-base --is-ancestor "!LOCAL_REV!" "!TARGET_REV!" >nul 2>&1
if errorlevel 1 goto :line_local_ahead
:line_switch
set "BV_UPDATE_FROM_SHA=!FROM_SHA!"
set "BLACKVAULT_UPDATE_REEXEC=1"
(
  git switch -q "!LINE_BRANCH!"
  if errorlevel 1 (
    echo ERROR: could not switch to !LINE_BRANCH! ^(see above^). Nothing was rebuilt or restarted.
    pause
    exit /b 1
  )
  git merge -q --ff-only "!TARGET_REV!"
  if errorlevel 1 (
    echo ERROR: switched to !LINE_BRANCH!, but could not fast-forward it to origin's copy ^(see above^).
    echo        The next run of update.bat pulls it. Nothing was rebuilt or restarted.
    pause
    exit /b 1
  )
  echo Switched to !LINE_BRANCH!. Restarting the update with its update.bat...
  echo.
  call "%~nx0" %*
  exit /b !errorlevel!
)
:line_done

:: ── Public URL, trusted proxies, direct access ────────────────
:: Mirrors update.sh and scripts/public-url-prompts.sh: change them together.
:: Here, after the pull and before the rebuild, as in update.sh; the
:: not-a-git-checkout path jumps to :rebuild, so it lands here too.
:: BLACKVAULT_PUBLIC_URL is required from this release on: the container will
:: not start without it. With no .env there is no public URL, so rebuilding
:: and restarting would take a running BlackVault down. Stop here instead,
:: before anything is rebuilt, as update.sh does.
::
:: End of input: the .sh prompt aborts when `read` hits EOF. `set /p` cannot
:: tell EOF from an empty line (both leave the variable unset and set
:: errorlevel 1), so a plain retry loop would spin forever once stdin is
:: exhausted. Three blank answers in a row abort instead: the same outcome
:: for a closed stdin, and a clear exit for someone who keeps pressing Enter.
if not exist ".env" goto :no_env_file
:: A marker left by a restore: the new image refuses to start while one is in
:: the uploads folder. Found here, before anything is asked, rebuilt or
:: stopped, the version that is running keeps running. As update.sh.
call :restore_markers
if defined BV_MARKERS goto :restore_marker_left

:: Checked again on purpose. cmd.exe re-reads a running batch file by byte
:: offset, so an older update.bat whose `git pull` just replaced this file
:: resumes partway through it, possibly past the check at the top and still
:: holding its own COMPOSE (which may be v1 docker-compose). Keep this call
:: here, right before the first compose command (the pull of the image).
call :require_compose
if not defined COMPOSE goto :compose_too_old

:: ── Mode, and the image (image mode) ──────────────────────────
:: Mirrors update.sh. FROM and TO name the version before and after this
:: update for the summary and update-history.log: the image tag in image
:: mode, build@<sha7> of the commit in build mode.
set "FROM=build@unknown"
if defined FROM_SHA set "FROM=build@!FROM_SHA:~0,7!"
if "!OLD_SOURCE!"=="image" if defined OLD_IMAGE call :ref_tag OLD_IMAGE
if "!OLD_SOURCE!"=="image" if defined OLD_IMAGE set "FROM=!REF_TAG!"
set "SOURCE=!OLD_SOURCE!"
if defined USE_IMAGES set "SOURCE=image"
set "UP_NO_BUILD="
set "UP_IMAGE="
set "IMAGE_REF="
set "IMAGE_TAG="
set "MODE=build"
if not "!SOURCE!"=="image" goto :mode_done
:: The image of the checked-out commit is waited for and pulled
:: (:pull_or_build) before anything is asked, snapshotted or stopped. Pull
:: and start get it through BLACKVAULT_IMAGE in this process; .env is
:: written only once it has started, so a stop or a failure before then
:: leaves .env naming the version that runs.
if not defined IS_GIT goto :image_needs_git
set "_HEAD="
for /f "usebackq delims=" %%H in (`git rev-parse HEAD 2^>nul`) do set "_HEAD=%%H"
call :image_tag _HEAD
if errorlevel 1 goto :image_unknown
echo Image: !IMAGE_REF!
call :pull_or_build IMAGE_REF
if errorlevel 1 goto :image_stopped
set "UP_IMAGE=!BV_UP_IMAGE!"
:: The image is ready, pulled or (when the user chose to) built locally;
:: Compose must not build it again.
set "UP_NO_BUILD=--no-build"
set "MODE=image"
set "TO=!IMAGE_TAG!"
:: Built locally for this run only; BLACKVAULT_SOURCE stays image.
if defined BV_BUILT set "MODE=build-fallback"
:mode_done
:: Build mode: build and start get the local build tag through this
:: process, so a BLACKVAULT_IMAGE left in .env never names the local build.
if not "!SOURCE!"=="image" set "UP_IMAGE=blackvault:local"
if "!MODE!"=="image" goto :mode_named
set "TO=build@unknown"
set "_HEAD="
if defined IS_GIT for /f "usebackq delims=" %%H in (`git rev-parse HEAD 2^>nul`) do set "_HEAD=%%H"
if defined _HEAD set "TO=build@!_HEAD:~0,7!"
:mode_named

call :read_env
if not defined ENV_PUBLIC_URL goto :upd_public_url_intro
echo.
echo Public URL is: !ENV_PUBLIC_URL!
set "YN_Q=Is this still current?"
call :prompt_yes_no y
if "!YN!"=="y" goto :upd_direct_access
:upd_public_url_intro
echo.
echo Public URL: the address people open BlackVault at, normally your reverse
echo proxy's HTTPS address, e.g. https://vault.example.com
set "URL_BLANKS=0"
:upd_ask_public_url
set "PUBLIC_URL="
set /p "PUBLIC_URL=Public URL: "
if defined PUBLIC_URL set "PUBLIC_URL=!PUBLIC_URL: =!"
if defined PUBLIC_URL set "PUBLIC_URL=!PUBLIC_URL:	=!"
if defined PUBLIC_URL (set "URL_BLANKS=0") else set /a URL_BLANKS+=1
if !URL_BLANKS! GEQ 3 goto :public_url_missing
call :valid_public_url PUBLIC_URL
if not errorlevel 1 goto :upd_public_url_write
echo   The URL must start with http:// or https:// and have no path, e.g. https://vault.example.com
goto :upd_ask_public_url

:upd_public_url_write
if "!PUBLIC_URL!"=="!ENV_PUBLIC_URL!" goto :upd_direct_access
call :set_env_value BLACKVAULT_PUBLIC_URL PUBLIC_URL
if errorlevel 1 goto :env_write_failed

:upd_direct_access
call :env_value BLACKVAULT_DIRECT_ACCESS_INITIAL
if defined _EV_SET goto :upd_trusted_proxies
echo.
echo This release can refuse connections that bypass your reverse proxy.
set "YN_Q=Keep allowing direct access by IP (http://<ip>:<port>)?"
call :prompt_yes_no y
set "DA_VALUE=off"
if "!YN!"=="y" set "DA_VALUE=on"
call :set_env_value BLACKVAULT_DIRECT_ACCESS_INITIAL DA_VALUE
if errorlevel 1 goto :env_write_failed

:upd_trusted_proxies
call :env_value BLACKVAULT_TRUSTED_PROXIES
if defined _EV_SET goto :public_settings_done
call :prompt_trusted_proxies
call :set_env_value BLACKVAULT_TRUSTED_PROXIES TRUSTED_PROXIES
if errorlevel 1 goto :env_write_failed
:public_settings_done
echo.

:: ── Field-encryption key ───────────────────────────────────────
:: Created only if missing; an existing key is never touched. The new image
:: refuses to start without one. Like everything after `git pull`, this also
:: runs when an OLDER update.bat pulled this file and resumed into it (see the
:: landing pads above), so the first upgrade into field encryption gets the
:: key and the snapshot below too. update.sh re-executes itself instead.
echo.
call :ensure_encryption_key
if errorlevel 1 goto :key_failed

:: ── Rebuild (build mode) ───────────────────────────────────────
if "!SOURCE!"=="image" goto :upd_rebuilt
echo Rebuilding BlackVault image...
set "BLACKVAULT_IMAGE=!UP_IMAGE!"
%COMPOSE% build --pull
set "_RB_RC=!errorlevel!"
set "BLACKVAULT_IMAGE="
if not "!_RB_RC!"=="0" goto :compose_failed
:upd_rebuilt

:: ── Snapshot the database, BEFORE the new image starts ─────────
:: Mirrors update.sh. On SQLite scripts\db-snapshot.bat stops the app; if it
:: fails, the old container is started again and the update stops.
echo.
echo Snapshotting the database...
call scripts\db-snapshot.bat
if errorlevel 1 goto :snapshot_failed

:: scripts\db-snapshot.bat also snapshotted the uploads folder
:: (unless it was empty or missing) and left its path in
:: backups\.uploads-snapshot-marker. Read it once, then remove it - never
:: write it to .env - and pass it to the ONE `up` below, so the app's own
:: startup step does not take a second snapshot of the same files.
:: Never let a value inherited from the caller reach `up`.
set "BLACKVAULT_UPLOADS_SNAPSHOT="
set "UPLOADS_SNAPSHOT_MARKER="
if exist "backups\.uploads-snapshot-marker" (
  for /f "usebackq delims=" %%M in ("backups\.uploads-snapshot-marker") do set "UPLOADS_SNAPSHOT_MARKER=%%M"
  del /f /q "backups\.uploads-snapshot-marker" >nul 2>&1
)

:: Set directly on this process (never on the caller: setlocal above), so it
:: reaches ONLY this `up -d`. Not unset afterwards on purpose: doing so right
:: after `up -d` with a plain `set` would reset the errorlevel the very next
:: line needs, and leaving it defined for the rest of this script (health
:: wait, logs) is harmless - nothing else here reads it.
if defined UPLOADS_SNAPSHOT_MARKER set "BLACKVAULT_UPLOADS_SNAPSHOT=!UPLOADS_SNAPSHOT_MARKER!"
:: The same for the image to start: what :pull_or_build got in image mode,
:: the local build tag in build mode.
if defined UP_IMAGE set "BLACKVAULT_IMAGE=!UP_IMAGE!"
echo.
echo Restarting...
%COMPOSE% up -d !UP_NO_BUILD!
if errorlevel 1 goto :compose_failed

:: Image mode: the new image runs, so .env now names it (or, after a local
:: build, names none: Compose's default is that build). --use-images also
:: records the mode here. A failed write is reported and the update goes on
:: (health wait, summary, history); the script then exits 1 at the end.
set "ENV_WRITE_FAILED="
if not "!SOURCE!"=="image" goto :upd_recorded
call :record_image IMAGE_REF
if errorlevel 1 set "ENV_WRITE_FAILED=1"
if "!OLD_SOURCE!"=="image" goto :upd_recorded
set "_SOURCE_IMAGE=image"
call :set_env_value BLACKVAULT_SOURCE _SOURCE_IMAGE
if not errorlevel 1 goto :upd_recorded
set "ENV_WRITE_FAILED=1"
echo ERROR: could not write BLACKVAULT_SOURCE=image to .env. Set it by hand.
:upd_recorded

echo.
echo Waiting for health check...
:: Polled for up to two minutes, as in update.sh: the app healthcheck runs
:: every 30s, so right after `up -d` its health is "starting". The
:: app logs the first-time setup token while it starts, so once it is
:: healthy :show_setup_token below finds the token in the log.
:: Only the status word "healthy" ends the wait: "unhealthy" and "starting"
:: keep polling, and the last status seen decides what is reported.
set "_HW=0"
set "_HF=0"
:upd_health_wait
call :health_status
if "!HEALTH!"=="healthy" goto :upd_health_done
:: Seen restarting, exited or missing three times: the app refuses to start
:: by exiting, and Docker starts it over and over. That is a failed start,
:: not a slow one, and the wait ends.
if "!HEALTH!"=="restarting" set /a _HF+=1
if "!HEALTH!"=="exited" set /a _HF+=1
if "!HEALTH!"=="missing" set /a _HF+=1
if !_HF! GEQ 3 goto :upd_health_done
set /a _HW+=1
if !_HW! GEQ 60 goto :upd_health_done
timeout /t 2 /nobreak >nul
goto :upd_health_wait
:upd_health_done
set "STATUS=did not become healthy within two minutes, check the logs"
if "!HEALTH!"=="unhealthy" set "STATUS=UNHEALTHY - the container's health check is failing, check the logs"
if "!HEALTH!"=="restarting" set "STATUS=NOT RUNNING - the container keeps restarting: the app stops during startup, and says why in its log: docker compose logs blackvault"
if "!HEALTH!"=="exited" set "STATUS=NOT RUNNING - the container has exited: the app stopped during startup, and says why in its log: docker compose logs blackvault"
if "!HEALTH!"=="missing" set "STATUS=NOT RUNNING - no running BlackVault container was found: docker compose logs blackvault"
if "!HEALTH!"=="healthy" set "STATUS=running"

:: ── Summary ───────────────────────────────────────────────────
call :read_env
echo.
echo ╔══════════════════════════════════════╗
if "!HEALTH!"=="healthy" echo ║   Update complete.                   ║
if not "!HEALTH!"=="healthy" echo ║   Update applied - app NOT healthy.  ║
echo ╚══════════════════════════════════════╝
echo.
echo   Status:   !STATUS!
echo   Version:  !FROM! -^> !TO! (!MODE!)
if defined ACTIVE_DATA_DIR echo   Data:     !ACTIVE_DATA_DIR!
echo   URL:      !ENV_PUBLIC_URL!
echo.
echo   To check logs: %COMPOSE% logs -f
echo.
:: ── Update history ────────────────────────────────────────────
:: One line per update that ended healthy: UTC time, from, to, mode. In image
:: mode "from" is the tag of the image that ran before, which BLACKVAULT_IMAGE
:: can be set back to (with the repository in front). As update.sh.
if not "!HEALTH!"=="healthy" goto :upd_history_done
set "_NOW="
for /f "usebackq delims=" %%T in (`powershell -NoProfile -NonInteractive -Command "[DateTime]::UtcNow.ToString('s') + 'Z'" 2^>nul`) do set "_NOW=%%T"
(echo !_NOW! !FROM! -^> !TO! !MODE!)>>"update-history.log" || echo Note: could not write update-history.log.
:upd_history_done
:: A .env that could not be written after the start (see above) fails the
:: update too; said here, before the pause, so it is on the screen.
if defined ENV_WRITE_FAILED echo ERROR: BlackVault was updated, but .env could not be written (see above).
:: ── First-time setup token (only while no admin account exists) ──
call :show_setup_token ENV_PUBLIC_URL
pause
:: A container that is unhealthy, keeps restarting, has exited or is not there
:: is a failed start for whoever started this script. One that is still
:: starting when the wait ran out is not: a slow first start can still come up.
if "!HEALTH!"=="unhealthy" exit /b 1
if "!HEALTH!"=="restarting" exit /b 1
if "!HEALTH!"=="exited" exit /b 1
if "!HEALTH!"=="missing" exit /b 1
if defined ENV_WRITE_FAILED exit /b 1
exit /b 0

:restore_marker_left
echo ERROR: the uploads folder holds a marker left by a restore: !BV_MARKERS!.
echo        This version of BlackVault refuses to start while a marker exists: the
echo        restore that left it may not have finished. If backups\ holds a
echo        restore-[time]-RECOVERY.txt file, follow it. If BlackVault is running
echo        and its records, photos and documents are what you expect, remove
echo        every marker with:
echo          !BV_MARKER_CMDS!
echo        Then run update.bat again. Nothing was rebuilt or restarted.
pause
exit /b 1

:bad_option
echo ERROR: unknown option "!BAD_OPTION!". The only option is --use-images.
echo        Nothing was rebuilt or restarted.
pause
exit /b 1

:use_images_refused
if not exist ".git" goto :use_images_zip
echo ERROR: --use-images needs git, and git was not found. Install git and run
echo        update.bat --use-images again.
goto :use_images_end
:use_images_zip
echo ERROR: --use-images needs a git checkout, and this install is not one (a ZIP
echo        download builds from source). To run the published image, re-install
echo        from a clone: git clone https://github.com/doomcrewinc/BlackVaultArmory.git
:use_images_end
echo        Nothing was changed.
pause
exit /b 1

:: :env_value refused the line (its Note is already on the screen).
:image_key_unreadable
echo ERROR: .env holds a !_UNREAD! line this script does not read: see the Note
echo        above. Correct it and run update.bat again.
echo        Nothing was rebuilt or restarted.
pause
exit /b 1

:line_unknown
echo ERROR: unknown line "!LINE!" in BLACKVAULT_LINE (.env): use latest or develop.
echo        Nothing was rebuilt or restarted.
pause
exit /b 1

:line_not_promoted
echo ERROR: BLACKVAULT_LINE=latest, but master does not contain the version this
echo        install runs (!RUNNING_REV:~0,7!, from !CURRENT_BRANCH!). Running master now would
echo        start an older version on a database a newer one may have changed.
echo        Wait for the next promotion to latest and run update.bat again, or
echo        set BLACKVAULT_LINE=develop in .env. Nothing was rebuilt or restarted.
pause
exit /b 1

:line_dirty
echo ERROR: this checkout has local changes, so it cannot switch to !LINE_BRANCH!.
echo        See them with: git status
echo        Nothing was rebuilt or restarted.
pause
exit /b 1

:line_local_ahead
echo ERROR: the local !LINE_BRANCH! branch has commits that origin does not, so
echo        this checkout is not switched to it. Nothing was rebuilt or restarted.
pause
exit /b 1

:image_needs_git
echo ERROR: .env has BLACKVAULT_SOURCE=image, which needs a git checkout, and this
echo        folder is not one (or git was not found). Set BLACKVAULT_SOURCE=build
echo        and remove the BLACKVAULT_IMAGE line in .env to build from source.
echo        Nothing was rebuilt or restarted.
pause
exit /b 1

:image_unknown
echo ERROR: could not work out the image for this commit. Nothing was rebuilt or restarted.
pause
exit /b 1

:: :pull_or_build stopped and said why.
:image_stopped
echo        .env is as it was. Nothing was rebuilt or restarted.
pause
exit /b 1

:provider_unreadable
echo ERROR: .env holds a BLACKVAULT_DB_PROVIDER line this script does not read:
echo        see the Note above. Correct it and run update.bat again.
echo        Nothing was rebuilt or restarted.
pause
exit /b 1

:: :env_value refused the DATA_DIR line (its Note is already on the screen).
:: The folder Docker will use is not known, so nothing can be checked or
:: snapshotted and no other folder is put in its place: stop before the pull.
:data_dir_unreadable
echo ERROR: .env holds a DATA_DIR line this script does not read: see the Note
echo        above. Correct it and run update.bat again.
echo        Nothing was rebuilt or restarted.
pause
exit /b 1

:: The folder DATA_DIR names does not exist: most often a disk or a network
:: share that is not mounted. Starting the app would create a new, empty
:: database there, and repointing .env would last beyond the next mount.
:: Stop before the pull, with .env as it is.
:data_dir_missing
echo ERROR: the data folder that DATA_DIR in .env names does not exist:
echo          !ACTIVE_DATA_DIR!
echo        If it is on a disk or a network share, is that mounted? Mount it and
echo        run update.bat again. If the data has moved, set DATA_DIR in .env to
echo        the folder that holds it. .env was not changed.
echo        Nothing was rebuilt or restarted.
pause
exit /b 1

:no_env_file
echo ERROR: No .env file, so no BLACKVAULT_PUBLIC_URL. BlackVault will not
echo        start without it. Run install.bat, or create .env with a line
echo        BLACKVAULT_PUBLIC_URL=https://vault.example.com and re-run update.bat.
echo        Nothing was rebuilt or restarted.
pause
exit /b 1

:public_url_missing
echo.
echo No input received; BLACKVAULT_PUBLIC_URL is required. Aborting.
pause
exit /b 1

:env_write_failed
echo ERROR: could not update .env. The previous .env is kept in .env.bak.
pause
exit /b 1

:env_update_failed
set "BV_NEW_DATA_DIR="
echo ERROR: could not update DATA_DIR in .env.
echo        Edit DATA_DIR in .env by hand, then re-run update.bat.
pause
exit /b 1

:compose_too_old
if defined _CV (
  echo ERROR: Docker Compose !_CV! is too old. BlackVault needs v2.20 or newer.
) else (
  echo ERROR: BlackVault needs Docker Compose v2.20 or newer, run as
  echo        'docker compose' ^(the Compose v2 plugin^).
  docker-compose version >nul 2>&1
  if not errorlevel 1 (
    echo        Only the old 'docker-compose' was found; it cannot read
    echo        BlackVault's docker-compose.yml.
  )
)
echo        Upgrade Docker Desktop: https://docs.docker.com/desktop/
echo        BlackVault was not rebuilt or restarted; the running copy keeps running.
pause
exit /b 1

:compose_failed
echo.
echo ERROR: docker compose failed. See the output above.
pause
exit /b 1

:key_failed
echo        Nothing was rebuilt or restarted.
pause
exit /b 1

:snapshot_failed
echo.
echo ERROR: the database snapshot failed, so the update stopped here. See above.
echo        The new version was NOT started.
del /f /q "backups\.uploads-snapshot-marker" >nul 2>&1
%COMPOSE% start blackvault >nul 2>&1
pause
exit /b 1

:: ════════════════════════════════════════════════════════════
:: Subroutines
:: ════════════════════════════════════════════════════════════

:: Mirrors require_compose / compose_version_ok in scripts/compose-provider.sh
:: (install.sh and update.sh source it; batch cannot, so change all three
:: together). docker-compose.yml uses depends_on.required: false, which needs
:: Docker Compose v2.20 or newer: older v2 rejects the file and v1
:: (docker-compose) cannot parse it, so the v1 fallback is gone on purpose.
:: Sets COMPOSE=docker compose when `docker compose version --short` is at
:: least 2.20 (a leading v is allowed), else leaves COMPOSE undefined and
:: _CV holding the version found (empty when there is no Compose v2).
:require_compose
set "COMPOSE="
set "_CV="
set "_CMAJ="
set "_CMIN="
for /f "usebackq delims=" %%V in (`docker compose version --short 2^>nul`) do if not defined _CV set "_CV=%%V"
if not defined _CV goto :eof
set "_CV=!_CV: =!"
if /i "!_CV:~0,1!"=="v" set "_CV=!_CV:~1!"
for /f "tokens=1,2 delims=.-+" %%A in ("!_CV!") do (
  set "_CMAJ=%%A"
  set "_CMIN=%%B"
)
if not defined _CMAJ goto :eof
if not defined _CMIN goto :eof
for /f "delims=0123456789" %%X in ("!_CMAJ!!_CMIN!") do goto :eof
if !_CMAJ! GTR 2 set "COMPOSE=docker compose"
if !_CMAJ! EQU 2 if !_CMIN! GEQ 20 set "COMPOSE=docker compose"
goto :eof

:: :restore_markers - looks in the uploads folder of the DATA_DIR in .env for
:: markers left by a restore: anything named .restore-[stamp].db-started with
:: a stamp that is not empty, a folder (what the restore program creates) or a
:: file. The rule of restore.bat, scripts\snapshot-restore.sh and the app's
:: own start. Sets BV_MARKERS to their paths (left undefined when there is
:: none) and BV_MARKER_CMDS to ONE command line that removes them all. A
:: DATA_DIR line :env_value refuses gives no marker here (the snapshot step
:: refuses that line), and neither does an uploads folder that is not there.
:: update.bat and rotate-key.bat carry the same copy: change them together.
:restore_markers
set "BV_MARKERS="
set "BV_MARKER_CMDS="
call :env_value DATA_DIR
if defined _EV_BAD goto :eof
set "BV_UP=!_EV!"
if not defined BV_UP set "BV_UP=.\data"
:: .env may spell the folder with forward slashes; `if exist` and `for` need backslashes.
set "BV_UP=!BV_UP:/=\!\uploads"
if not exist "!BV_UP!\" goto :eof
for /d %%M in ("!BV_UP!\.restore-*.db-started") do (set "BV_ONE=%%~nxM"& call :restore_marker_add)
for %%M in ("!BV_UP!\.restore-*.db-started") do (set "BV_ONE=%%~nxM"& call :restore_marker_add)
goto :eof

:: :restore_marker_add - adds the marker named in BV_ONE to BV_MARKERS and its
:: clear-marker command to BV_MARKER_CMDS, joined with ^&^& so that the whole
:: is one command line. The stamp is quoted: a hand-made name may hold a space.
:restore_marker_add
:: The stamp is the name without ".restore-" (9 characters) and ".db-started" (11).
set "BV_ONE=!BV_ONE:~9,-11!"
if not defined BV_ONE goto :eof
if defined BV_MARKERS set "BV_MARKERS=!BV_MARKERS!, "
set "BV_MARKERS=!BV_MARKERS!!BV_UP!\.restore-!BV_ONE!.db-started"
if defined BV_MARKER_CMDS set "BV_MARKER_CMDS=!BV_MARKER_CMDS! && "
set "BV_MARKER_CMDS=!BV_MARKER_CMDS!docker compose run --rm -T --no-deps --user 0:0 --entrypoint /bin/sh -v "!CD!\backups:/bv-backups:ro" -v "!CD!\scripts\snapshot-restore.sh:/bv-snapshot-restore.sh:ro" blackvault /bv-snapshot-restore.sh clear-marker /app/uploads "!BV_ONE!""
goto :eof

:: :env_value KEY - the value of KEY in .\.env in _EV, read the way Docker
:: Compose reads the file. Mirrors env_value in scripts/compose-provider.sh:
:: change them together. _EV is undefined when KEY is unset or empty, or there
:: is no .env; _EV_SET is 1 when .env assigns KEY at all, even to nothing.
:: Forms read:
::   KEY=value      export KEY=value      KEY = value   (spaces or tabs)
::   KEY="value"    KEY='value'           one pair of quotes removed
::   KEY=value # comment                  cut at the first space before a #
:: with leading whitespace and CRLF allowed, lines starting with # ignored,
:: and the LAST assignment winning. A Windows path is best written unquoted.
:: A line whose value Compose would change or reject, or that batch cannot
:: split, is REFUSED: _EV stays undefined, _EV_BAD is set and a Note says how
:: to write the line. The caller must not go on as if the key were unset.
:: Refused:
::   a $ in an unquoted or double-quoted value (Compose substitutes $VAR);
::   in double quotes, a \ before a b f n r t v 0 or another \ (Compose
::   unescapes those: "C:\new" holds a newline) or before the closing quote;
::   any other \ there is text, so "C:\BlackVault\Data" is read;
::   in single quotes, an apostrophe inside the value or a \ before the
::   closing quote; KEY: value when no KEY= line follows it; a quoted value
::   followed by a comment or other text; a double quote anywhere except as
::   the one pair around the whole value; a value that starts with =.
::   a ! anywhere on a line assigning KEY, a comment on it included:
::   delayed expansion would drop it from the value without a trace;
::   a leading ~ in a folder key (one whose name ends in _DIR: DATA_DIR,
::   BLACKVAULT_BACKUP_DIR): Compose puts the home folder in its place.
::   a KEY line that is the first line of a .env starting with a byte order
::   mark (a mark before a comment line or before another key is harmless).
:: Not told apart: a bare KEY line (no = at all) reads here as KEY= (set to
:: nothing); Compose takes the value from the environment for such a line.
:: The backslash rules were probed against one version of Compose (compose-go
:: v2.16.1); an older Docker Compose was not run.
:env_value
set "_EV="
set "_EV_SET="
set "_EV_BAD="
set "_EV_CUT="
if not exist ".env" goto :eof
:: A .env saved with a byte order mark, whose FIRST line sets the key (KEY=,
:: KEY:, with or without export), refuses the key. The mark is one or three
:: characters to this script, depending on the code page, and `if` treats it
:: as no character at all on a UTF-8 code page, so nothing below can be
:: relied on to see the key behind it, or to miss it. Found here by what is
:: NOT at the start of line 1: a letter, a digit, _, # or white space.
findstr /n /r /c:"^[^a-zA-Z0-9_# 	][ 	]*%~1[ 	]*[=:]" /c:"^[^a-zA-Z0-9_# 	][^a-zA-Z0-9_# 	][^a-zA-Z0-9_# 	][ 	]*%~1[ 	]*[=:]" /c:"^[^a-zA-Z0-9_# 	][ 	]*export[ 	][ 	]*%~1[ 	]*[=:]" /c:"^[^a-zA-Z0-9_# 	][^a-zA-Z0-9_# 	][^a-zA-Z0-9_# 	][ 	]*export[ 	][ 	]*%~1[ 	]*[=:]" ".env" 2>nul | findstr /b /c:"1:" >nul 2>&1
if not errorlevel 1 goto :env_value_bom
for /f "usebackq eol=# tokens=1,* delims==" %%A in (".env") do for /f "tokens=1,2,3" %%K in ("%%A") do (
  if "%%L"=="" if "%%K"=="%~1" (set "_EV=%%B"& set "_EV_SET=1")
  if "%%M"=="" if "%%K"=="export" if "%%L"=="%~1" (set "_EV=%%B"& set "_EV_SET=1")
)
:: for /f took every = after the key as one separator, so a value that
:: starts with = has lost it: such a line, anywhere in the file, refuses the key.
findstr /r /c:"^[ 	]*%~1[ 	]*==" /c:"^[ 	]*export[ 	][ 	]*%~1[ 	]*==" ".env" >nul 2>&1
if not errorlevel 1 set "_EV_SET=1" & goto :env_value_bad
:: A ! on a line assigning the key, anywhere in the file, refuses the key.
:: The pattern holds a ! of its own, so it is searched for with delayed
:: expansion off.
setlocal DisableDelayedExpansion
findstr /r /c:"^[ 	]*%~1[ 	]*=.*!" /c:"^[ 	]*export[ 	][ 	]*%~1[ 	]*=.*!" ".env" >nul 2>&1
if not errorlevel 1 (endlocal & set "_EV_SET=1" & goto :env_value_bad)
endlocal
:: A KEY: value line never reached the loop above as KEY. Compose uses the
:: LAST assignment of a key, so such a line refuses the key only when no
:: KEY= line comes after it (line numbers from findstr /n).
set "_EVY=0"
set "_EVA=0"
for /f "usebackq delims=:" %%N in (`findstr /n /r /c:"^[ 	]*%~1[ 	]*:" /c:"^[ 	]*export[ 	][ 	]*%~1[ 	]*:" ".env" 2^>nul`) do set "_EVY=%%N"
if "!_EVY!"=="0" goto :env_value_trim
for /f "usebackq delims=:" %%N in (`findstr /n /r /c:"^[ 	]*%~1[ 	]*=" /c:"^[ 	]*export[ 	][ 	]*%~1[ 	]*=" ".env" 2^>nul`) do set "_EVA=%%N"
if !_EVY! GTR !_EVA! set "_EV_SET=1" & goto :env_value_bad
:env_value_trim
if not defined _EV goto :env_value_done
if "!_EV:~0,1!"==" " set "_EV=!_EV:~1!" & goto :env_value_trim
if "!_EV:~0,1!"=="	" set "_EV=!_EV:~1!" & goto :env_value_trim
if "!_EV:~-1!"==" " set "_EV=!_EV:~0,-1!" & goto :env_value_trim
if "!_EV:~-1!"=="	" set "_EV=!_EV:~0,-1!" & goto :env_value_trim
if defined _EV_CUT goto :env_value_dollar
set "_EVQ=!_EV:"=!"
if not "!_EVQ!"=="!_EV!" goto :env_value_dquote
if "!_EV:~0,1!"=="'" goto :env_value_squote
:: Unquoted: cut at the first space that is followed by #. A tab before the
:: # does not start a comment, and neither does a # that opens the value.
set "_EV_CUT=1"
if "!_EV:#=!"=="!_EV!" goto :env_value_dollar
set "_EVI=1"
:env_value_scan
if "!_EV:~%_EVI%,1!"=="" goto :env_value_dollar
if "!_EV:~%_EVI%,2!"==" #" set "_EV=!_EV:~0,%_EVI%!" & goto :env_value_trim
set /a _EVI+=1
goto :env_value_scan
:env_value_dollar
if not "!_EV:$=!"=="!_EV!" goto :env_value_bad
goto :env_value_done
:env_value_dquote
:: Without its double quotes the value must equal the value without its
:: first and last characters: exactly one pair, around the whole value.
if not "!_EV:~1,-1!"=="!_EVQ!" goto :env_value_bad
set "_EV=!_EVQ!"
if not defined _EV goto :env_value_done
if not "!_EV:$=!"=="!_EV!" goto :env_value_bad
if "!_EV:\=!"=="!_EV!" goto :env_value_done
:: Each \ and the character after it. IF compares with case, as Compose
:: does: \r is a carriage return to Compose, \R is two characters.
set "_EVI=0"
:env_value_escape
set "_EVC=!_EV:~%_EVI%,2!"
if not defined _EVC goto :env_value_done
set /a _EVI+=1
if not "!_EVC:~0,1!"=="\" goto :env_value_escape
if "!_EVC!"=="\" goto :env_value_bad
if "!_EVC!"=="\\" goto :env_value_bad
for %%E in (a b f n r t v 0) do if "!_EVC!"=="\%%E" goto :env_value_bad
goto :env_value_escape
:env_value_squote
if "!_EV:~1,1!"=="" goto :env_value_bad
if not "!_EV:~-1!"=="'" goto :env_value_bad
set "_EV=!_EV:~1,-1!"
if not defined _EV goto :env_value_done
if not "!_EV:'=!"=="!_EV!" goto :env_value_bad
if "!_EV:~-1!"=="\" goto :env_value_bad
goto :env_value_done
:env_value_bom
set "_EV="
set "_EV_SET=1"
set "_EV_BAD=1"
echo Note: the %~1 line in .env is written in a form this script does not read:
echo       .env starts with a byte order mark, and that line is its first.
echo       Save .env without a byte order mark (in Notepad: Save As, encoding
echo       UTF-8, not UTF-8 with BOM), or put a comment line first.
goto :env_value_done
:env_value_bad
set "_EV="
set "_EV_BAD=1"
echo Note: the %~1 line in .env is written in a form this script does not read:
echo       Docker Compose would change its value, or reject the line. Rewrite
echo       that line, or delete it, as %~1=value with the final value spelled
echo       out and no $ in it: best for a Windows path. In single quotes the
echo       value must hold no apostrophe and not end in a backslash. In double
echo       quotes it must hold no $ and no backslash before a b f n r t v 0,
echo       another backslash or the closing quote. Nothing may follow a
echo       closing quote, and a %~1: value line must become %~1=value. The
echo       line must hold no exclamation mark, and a folder must not start
echo       with ~: write the full path.
:env_value_done
set "_EVK=%~1"
if defined _EV if "!_EVK:~-4!"=="_DIR" if "!_EV:~0,1!"=="~" goto :env_value_bad
set "_EVK="
set "_EVQ="
set "_EVC="
goto :eof

:: Mirrors provider_from_env in scripts/compose-provider.sh. Sets DB_PROVIDER
:: (a variable of this script only) from the last BLACKVAULT_DB_PROVIDER= line
:: in .env, ignoring case, whitespace and quotes. Installs made before
:: PostgreSQL support have no such line (or no .env at all) and were always
:: SQLite. A plain DB_PROVIDER line is ignored, as docker-compose.yml ignores it.
:: A line :env_value refuses gives DB_PROVIDER=unreadable, never sqlite.
:provider_from_env
call :env_value BLACKVAULT_DB_PROVIDER
set "DB_PROVIDER=unreadable"
if defined _EV_BAD goto :eof
set "_PV=!_EV!"
if defined _PV set "_PV=!_PV: =!"
if defined _PV set "_PV=!_PV:	=!"
if defined _PV set "_PV=!_PV:"=!"
if defined _PV set "_PV=!_PV:'=!"
set "DB_PROVIDER=sqlite"
if not defined _PV goto :eof
if /i "!_PV!"=="sqlite" goto :eof
set "DB_PROVIDER=!_PV!"
if /i "!_PV!"=="postgres" set "DB_PROVIDER=postgres"
if /i "!_PV!"=="postgresql" set "DB_PROVIDER=postgres"
goto :eof

:: Mirrors check_postgres_env in scripts/compose-provider.sh. Warns when .env
:: says BLACKVAULT_DB_PROVIDER=postgres but lacks a key the single compose file needs to
:: run PostgreSQL. Only warns; never stops the script. A key whose line
:: :env_value refuses is there, so it is not called missing (its Note says so),
:: and nothing is said at all when the provider line itself was refused.
:check_postgres_env
if "!DB_PROVIDER!"=="unreadable" goto :eof
call :env_value COMPOSE_PROFILES
set "_CP=!_EV!"
if defined _EV_BAD set "_CP=postgres"
call :env_value BLACKVAULT_POSTGRES_PASSWORD
set "_PW=!_EV!"
if defined _EV_BAD set "_PW=unreadable"
call :env_value BLACKVAULT_DATABASE_URL
set "_DU=!_EV!"
if defined _EV_BAD set "_DU=postgres://unreadable"
set "_EV="
if defined _CP set "_CP=!_CP: =!"
if defined _CP set "_CP=!_CP:"=!"
if defined _DU set "_DU=!_DU:"=!"
set "_MISSING="
if not defined _CP (
  set "_MISSING=!_MISSING! COMPOSE_PROFILES=postgres"
) else (
  if "!_CP:postgres=!"=="!_CP!" set "_MISSING=!_MISSING! COMPOSE_PROFILES=postgres"
)
if not defined _PW set "_MISSING=!_MISSING! BLACKVAULT_POSTGRES_PASSWORD"
set "_DU_OK="
if defined _DU if /i "!_DU:~0,11!"=="postgres://" set "_DU_OK=1"
if defined _DU if /i "!_DU:~0,13!"=="postgresql://" set "_DU_OK=1"
if not defined _DU_OK set "_MISSING=!_MISSING! BLACKVAULT_DATABASE_URL=postgresql://..."
set "_PW="
if not defined _MISSING goto :eof
echo WARNING: .env says BLACKVAULT_DB_PROVIDER=postgres but is missing:!_MISSING!
echo    A PostgreSQL install needs all four of these in .env:
echo      COMPOSE_PROFILES=postgres
echo      BLACKVAULT_DB_PROVIDER=postgres
echo      BLACKVAULT_POSTGRES_PASSWORD=^<48 hex characters^>
echo      BLACKVAULT_DATABASE_URL=postgresql://blackvault:^<same password^>@db:5432/blackvault
echo    See .env.example. If this is a SQLite install, set BLACKVAULT_DB_PROVIDER=sqlite instead.
goto :eof

:: Sets IS_DIR=1 when %1 is an existing directory, else clears it.
:is_dir
set "IS_DIR="
set "_ATTR="
for %%I in ("%~1") do set "_ATTR=%%~aI"
if defined _ATTR if /i "!_ATTR:~0,1!"=="d" set "IS_DIR=1"
goto :eof

:: :legacy_data_dir - the folder DATA_DIR names exists and holds no SQLite
:: database. Looks for one in the legacy locations and repoints DATA_DIR in
:: .env at it only when someone at a console answers yes (default no): a
:: disk or share that is not fully mounted must not move .env for good. With
:: the input redirected (Task Scheduler, a pipe) nobody is asked and .env is
:: left as it is. Mirrors the legacy check in update.sh. errorlevel 1 only
:: when .env could not be written.
:legacy_data_dir
set "LEGACY_DATA_DIR="
if exist "data\db\vault.db" set "LEGACY_DATA_DIR=!CD!\data"
if not defined LEGACY_DATA_DIR if exist "!USERPROFILE!\.blackvault\db\vault.db" set "LEGACY_DATA_DIR=!USERPROFILE!\.blackvault"
if defined LEGACY_DATA_DIR goto :legacy_data_dir_found
echo    No existing database found in any known location.
echo    This may be a fresh install - continuing.
exit /b 0
:legacy_data_dir_found
echo    A database was found in another folder: !LEGACY_DATA_DIR!\db\vault.db
set "YN=n"
powershell -NoProfile -NonInteractive -Command "if ([Console]::IsInputRedirected) { exit 1 } else { exit 0 }" >nul 2>&1
if errorlevel 1 goto :legacy_data_dir_answered
echo    If DATA_DIR names a disk or a share that is not fully mounted, answer n.
set "YN_Q=   Point DATA_DIR in .env at !LEGACY_DATA_DIR!?"
call :prompt_yes_no n
:legacy_data_dir_answered
if "!YN!"=="y" goto :legacy_data_dir_repoint
echo WARNING: DATA_DIR in .env is left unchanged (!ACTIVE_DATA_DIR!).
echo    If the database in !LEGACY_DATA_DIR! is your data, set this line in
echo    .env by hand and run update.bat again:
echo      DATA_DIR=!LEGACY_DATA_DIR!
echo    Continuing update...
echo.
exit /b 0
:legacy_data_dir_repoint
echo    Repointing DATA_DIR in .env:
echo      from: !ACTIVE_DATA_DIR!
echo      to:   !LEGACY_DATA_DIR!
copy /Y ".env" ".env.bak" >nul
if errorlevel 1 exit /b 1
:: Rewrite the DATA_DIR line, in any form :env_value reads.
:: The new path goes through the environment, not quoting.
set "BV_NEW_DATA_DIR=!LEGACY_DATA_DIR!"
powershell -NoProfile -NonInteractive -Command "$ErrorActionPreference = 'Stop'; $p = Join-Path (Get-Location) '.env'; $l = [IO.File]::ReadAllLines($p) | ForEach-Object { if ($_ -match '^\s*(export\s+)?DATA_DIR\s*=') { 'DATA_DIR=' + $env:BV_NEW_DATA_DIR } else { $_ } }; [IO.File]::WriteAllLines($p, [string[]]$l)"
if errorlevel 1 exit /b 1
set "BV_NEW_DATA_DIR="
set "ACTIVE_DATA_DIR=!LEGACY_DATA_DIR!"
echo    .env updated, backup in .env.bak. Continuing update...
echo.
exit /b 0

:: :health_status - sets HEALTH for the blackvault container. Mirrors
:: container_health in scripts/compose-provider.sh: change them together.
:: `%COMPOSE% ps -a -q blackvault` gives its id, and `docker inspect` (the
:: template is BV_HEALTH_FORMAT in that file) prints "<state> <health>
:: <one-off>" for each container: both answer on every Docker Compose this
:: project supports (2.20 rejects a `docker compose ps --format` template).
:: The id is asked for, not the container name, because a
:: docker-compose.override.yml can rename it. -a also lists a stopped
:: container, and `docker compose run` ones: the service's own is the one
:: whose one-off label is False.
::   healthy     running, and its health check passes
::   unhealthy   running, and its health check fails
::   restarting  the app stopped and Docker is starting it again
::   exited      stopped (exited or dead)
::   missing     the queries worked and there is no blackvault container
:: and leaves it undefined for anything else: still starting, no health
:: check, or a query that failed. A failed query says nothing about the
:: container and is never taken for "missing". The line BV-PS-OK is
:: printed only when the ps query worked; the inspect query worked when it
:: printed a line (_HI).
:health_status
set "HEALTH="
set "_HIDS="
set "_HQ="
set "_HI="
set "_HST="
set "_HH="
for /f "usebackq delims=" %%S in (`%COMPOSE% ps -a -q blackvault 2^>nul ^&^& echo BV-PS-OK`) do if "%%S"=="BV-PS-OK" (set "_HQ=1") else set "_HIDS=!_HIDS! %%S"
if not defined _HQ goto :eof
if not defined _HIDS set "HEALTH=missing"
if not defined _HIDS goto :eof
for /f "tokens=1-3" %%A in ('docker inspect --format "{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}} {{index .Config.Labels `com.docker.compose.oneoff`}}" !_HIDS! 2^>nul') do (
  set "_HI=1"
  if "%%C"=="False" if not defined _HST (
    set "_HST=%%A"
    set "_HH=%%B"
  )
)
if not defined _HST if defined _HI set "HEALTH=missing"
if not defined _HST goto :eof
if "!_HST!"=="restarting" set "HEALTH=restarting"
if "!_HST!"=="exited" set "HEALTH=exited"
if "!_HST!"=="dead" set "HEALTH=exited"
if not "!_HST!"=="running" goto :eof
if "!_HH!"=="healthy" set "HEALTH=healthy"
if "!_HH!"=="unhealthy" set "HEALTH=unhealthy"
goto :eof

:: :valid_public_url VAR - errorlevel 0 when the value of VAR is
:: http(s)://host[:port][/], else 1. Mirrors valid_public_url in
:: scripts/public-url-prompts.sh (^https?://[A-Za-z0-9.-]+(:[0-9]{1,5})?/?$,
:: case-sensitive like the bash regex): change them together.
:: Takes a variable NAME, not a value: CALL re-expands its arguments, which
:: would mangle ^, %% and ! in whatever the user typed.
:valid_public_url
set "VPU=!%~1!"
if not defined VPU exit /b 1
:: A double quote would break the FOR /F below; the regex rejects it anyway.
set "VPU_NQ=!VPU:"=!"
if not "!VPU_NQ!"=="!VPU!" exit /b 1
set "VPU_REST="
if "!VPU:~0,8!"=="https://" set "VPU_REST=!VPU:~8!"
if "!VPU:~0,7!"=="http://" set "VPU_REST=!VPU:~7!"
if not defined VPU_REST exit /b 1
if "!VPU_REST:~-1!"=="/" set "VPU_REST=!VPU_REST:~0,-1!"
if not defined VPU_REST exit /b 1
if "!VPU_REST:~0,1!"==":" exit /b 1
:: Every allowed character is a delimiter, so any token left over is a
:: character the regex does not allow. eol is set to a delimiter so no line
:: is ever skipped as a comment (the default eol, ;, is not allowed).
for /f "eol=: delims=ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789.-:" %%X in ("!VPU_REST!") do exit /b 1
:: No colon: host only, and the host is already known to be non-empty.
set "VPU_PORT=!VPU_REST:*:=!"
if "!VPU_PORT!"=="!VPU_REST!" exit /b 0
:: After the first colon: 1-5 digits and nothing else (a second colon fails).
if not defined VPU_PORT exit /b 1
if not "!VPU_PORT:~5!"=="" exit /b 1
:: for /f skips a value whose first character is its eol character, ";" here,
:: and such a value would pass the digit check unexamined: a ";" anywhere in
:: the port is refused first.
if not "!VPU_PORT:;=!"=="!VPU_PORT!" exit /b 1
for /f "delims=0123456789" %%X in ("!VPU_PORT!") do exit /b 1
exit /b 0

:: :prompt_yes_no DEFAULT - asks the question in YN_Q and sets YN to y or n.
:: Mirrors prompt_yes_no in scripts/public-url-prompts.sh: Enter (or end of
:: input, which set /p cannot tell apart from Enter) takes DEFAULT, so this
:: never loops at end of input.
:prompt_yes_no
set "YN_HINT=[y/N]"
if "%~1"=="y" set "YN_HINT=[Y/n]"
:prompt_yes_no_again
set "YN_INPUT="
set /p "YN_INPUT=!YN_Q! !YN_HINT!: "
if defined YN_INPUT set "YN_INPUT=!YN_INPUT:"=!"
if defined YN_INPUT set "YN_INPUT=!YN_INPUT: =!"
if not defined YN_INPUT set "YN_INPUT=%~1"
set "YN="
for %%V in (y yes) do if /i "!YN_INPUT!"=="%%V" set "YN=y"
for %%V in (n no) do if /i "!YN_INPUT!"=="%%V" set "YN=n"
if defined YN goto :eof
echo   Please answer y or n.
goto :prompt_yes_no_again

:: Mirrors prompt_trusted_proxies in scripts/public-url-prompts.sh. Sets
:: TRUSTED_PROXIES with spaces and tabs removed; undefined when left blank.
:prompt_trusted_proxies
echo.
echo Trusted proxies: IPs, CIDR ranges or host names your reverse proxy connects
echo from, comma-separated (e.g. 172.28.0.0/16). Leave blank if you have none yet.
set "TRUSTED_PROXIES="
set /p "TRUSTED_PROXIES=Trusted proxies []: "
if defined TRUSTED_PROXIES set "TRUSTED_PROXIES=!TRUSTED_PROXIES: =!"
if defined TRUSTED_PROXIES set "TRUSTED_PROXIES=!TRUSTED_PROXIES:	=!"
goto :eof

:: Sets ENV_PUBLIC_URL from .env, as :env_value reads it, then without any
:: space, tab or quote left inside it (a URL holds none).
:read_env
call :env_value BLACKVAULT_PUBLIC_URL
set "ENV_PUBLIC_URL=!_EV!"
if defined ENV_PUBLIC_URL set "ENV_PUBLIC_URL=!ENV_PUBLIC_URL: =!"
if defined ENV_PUBLIC_URL set "ENV_PUBLIC_URL=!ENV_PUBLIC_URL:	=!"
if defined ENV_PUBLIC_URL set "ENV_PUBLIC_URL=!ENV_PUBLIC_URL:"=!"
if defined ENV_PUBLIC_URL set "ENV_PUBLIC_URL=!ENV_PUBLIC_URL:'=!"
goto :eof

:: :set_env_value KEY VAR - replace or append KEY=<value of VAR> in .env and
:: keep the previous file as .env.bak. Mirrors set_env_value in
:: scripts/public-url-prompts.sh.
::   * Every other line is kept byte for byte, including its line ending
::     (the file is read and written as Latin-1, which round-trips any byte).
::     findstr /v was tried first and cannot do this: it copies a last line
::     that has no newline without adding one, so the appended KEY= line was
::     glued onto it (seen in the Windows CI job).
::   * A missing final newline is added before the new line, in the file's
::     own style (CRLF if it has any CRLF, else LF).
::   * The value is never interpreted: it is passed by variable NAME (CALL
::     would re-expand a value passed directly) and reaches PowerShell through
::     the environment, never through quoting.
::   * WriteAllText truncates the existing .env rather than replacing it, so
::     the ACL install.bat put on .env is kept.
:: errorlevel 1 when .env could not be backed up or rewritten.
:set_env_value
copy /y ".env" ".env.bak" >nul
if errorlevel 1 exit /b 1
set "BV_KEY=%~1"
set "BV_VALUE=!%~2!"
powershell -NoProfile -NonInteractive -Command "$ErrorActionPreference = 'Stop'; $e = [Text.Encoding]::GetEncoding(28591); $p = Join-Path (Get-Location) '.env'; $t = [IO.File]::ReadAllText($p, $e); $cr = [string][char]13; $lf = [string][char]10; $nl = $lf; if ($t.Length -eq 0 -or $t.Contains($cr + $lf)) { $nl = $cr + $lf }; $t = [regex]::Replace($t, '(?m)^' + [regex]::Escape($env:BV_KEY) + '=[^\n]*(\n|$)', ''); if ($t.Length -gt 0 -and -not $t.EndsWith($lf)) { $t += $nl }; [IO.File]::WriteAllText($p, $t + $env:BV_KEY + '=' + $env:BV_VALUE + $nl, $e)"
set "_SEV_FAILED="
if errorlevel 1 set "_SEV_FAILED=1"
set "BV_KEY="
set "BV_VALUE="
if defined _SEV_FAILED exit /b 1
exit /b 0

:: :show_setup_token VAR - prints the first-time setup token from the
:: container log in a boxed block, with the public URL held in VAR; prints
:: nothing when the log has no token line (an admin already exists). Mirrors
:: show_setup_token in scripts/setup-token.sh: change them together. The app
:: prints a new token at every start while no admin exists, and one
:: "[auth] First admin created" line when that admin is created; the LAST
:: line of either kind decides, so a token that was already used (the log
:: outlives an update that changes nothing) is not shown again.
:: Only the XXXX-XXXX-XXXX-XXXX code is taken from the line; the
:: text around it is ASCII, because the log line's em dash garbles in the
:: console code page. Takes a variable NAME, like :valid_public_url.
:show_setup_token
set "_ST_URL=!%~1!"
set "_ST_LINE="
set "_ST_CODE="
for /f "usebackq delims=" %%L in (`%COMPOSE% logs blackvault 2^>nul ^| findstr /l /c:"[auth] Setup token:" /c:"[auth] First admin created"`) do set "_ST_LINE=%%L"
if not defined _ST_LINE goto :eof
:: Everything after "Setup token", then the first word after ": ". The
:: admin-created line holds no "setup token" in any letter case (the search
:: of !VAR:*text=! ignores case), so it comes back whole and ends here.
set "_ST_REST=!_ST_LINE:*Setup token=!"
if "!_ST_REST!"=="!_ST_LINE!" goto :eof
for /f "tokens=1 delims=: " %%T in ("!_ST_REST!") do set "_ST_CODE=%%T"
if not defined _ST_CODE goto :eof
:: Exactly XXXX-XXXX-XXXX-XXXX: 19 characters, dashes at 5, 10 and 15, and
:: only capital letters and digits otherwise. eol is a character that cannot
:: be left after the dashes are removed, so no value is skipped as a comment.
if "!_ST_CODE:~18,1!"=="" goto :eof
if not "!_ST_CODE:~19!"=="" goto :eof
if not "!_ST_CODE:~4,1!!_ST_CODE:~9,1!!_ST_CODE:~14,1!"=="---" goto :eof
set "_ST_ALNUM=!_ST_CODE:-=!"
if "!_ST_ALNUM:~15,1!"=="" goto :eof
for /f "eol=- delims=ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789" %%X in ("!_ST_ALNUM!") do goto :eof
if defined _ST_URL if "!_ST_URL:~-1!"=="/" set "_ST_URL=!_ST_URL:~0,-1!"
echo   ============================================================
echo    First-time setup: open !_ST_URL!/setup
echo    and enter the setup token: !_ST_CODE!
echo   ============================================================
goto :eof

:: :ensure_encryption_key - mirrors ensure_encryption_key in
:: scripts/encryption-key.sh; install.bat and update.bat carry identical
:: copies (scripts/bat-shared-subroutines.test.ts): change all three together.
:: Creates secrets\blackvault_encryption_key (64 lowercase hex characters from
:: the OS CSPRNG; PowerShell's random cmdlet is NOT used, it is not
:: cryptographically secure) only when it does not exist: an existing key
:: is never touched, it may be the only key the database is encrypted with.
:: The ACL is restricted to the current user on the EMPTY file before any
:: key material is written (as rotate-key.bat does); a failed icacls aborts.
:: errorlevel 0 when the key file exists afterwards, 1 with a message when it
:: could not be created. Never echoes the key.
:: When the key is held in BLACKVAULT_ENCRYPTION_KEY (a
:: non-empty line in .env, or set in this console) no key file is created -
:: a second, different key would make the app refuse to start (KEY_CONFLICT).
:: The .env line is read by :env_value; a line it cannot read, or a value
:: that is not 64 hex characters (the app would refuse it), stops here with
:: errorlevel 1 instead of being taken for "no key" or for a usable one.
:: Spaces and tabs around the value (inside quotes) are dropped first, as the
:: app trims it; a value of nothing else is no key.
:ensure_encryption_key
set "_EK=secrets\blackvault_encryption_key"
if exist "!_EK!" (
  echo Encryption key: secrets\blackvault_encryption_key ^(existing, unchanged^)
  exit /b 0
)
if defined BLACKVAULT_ENCRYPTION_KEY (
  echo Encryption key: BLACKVAULT_ENCRYPTION_KEY ^(from the console environment^) - no key file created
  if not exist "secrets\" mkdir "secrets" 2>nul
  exit /b 0
)
call :env_value BLACKVAULT_ENCRYPTION_KEY
set "_EK_ENV="
:ensure_key_trim
if not defined _EV goto :ensure_key_trimmed
if "!_EV:~0,1!"==" " set "_EV=!_EV:~1!" & goto :ensure_key_trim
if "!_EV:~0,1!"=="	" set "_EV=!_EV:~1!" & goto :ensure_key_trim
if "!_EV:~-1!"==" " set "_EV=!_EV:~0,-1!" & goto :ensure_key_trim
if "!_EV:~-1!"=="	" set "_EV=!_EV:~0,-1!" & goto :ensure_key_trim
:ensure_key_trimmed
if defined _EV set "_EK_ENV=1"
if defined _EV if "!_EV:~63,1!"=="" set "_EK_ENV=malformed"
if defined _EV if not "!_EV:~64!"=="" set "_EK_ENV=malformed"
if defined _EV if not "!_EV:;=!"=="!_EV!" set "_EK_ENV=malformed"
if defined _EV for /f "delims=0123456789abcdefABCDEF" %%X in ("!_EV!") do set "_EK_ENV=malformed"
set "_EV="
if defined _EV_BAD goto :ensure_key_unreadable
if "!_EK_ENV!"=="malformed" goto :ensure_key_malformed
if not defined _EK_ENV goto :ensure_key_no_env_key
echo Encryption key: BLACKVAULT_ENCRYPTION_KEY ^(from .env^) - no key file created
:: docker-compose.yml mounts secrets\ with create_host_path: false.
if not exist "secrets\" mkdir "secrets" 2>nul
exit /b 0
:ensure_key_no_env_key
if not exist "secrets\" mkdir "secrets" 2>nul
if not exist "secrets\" goto :ensure_key_failed
set "_KEY="
for /f "usebackq delims=" %%K in (`powershell -NoProfile -NonInteractive -Command "$b = New-Object byte[] 32; [Security.Cryptography.RNGCryptoServiceProvider]::new().GetBytes($b); -join ($b | ForEach-Object { $_.ToString('x2') })" 2^>nul`) do set "_KEY=%%K"
if not defined _KEY goto :ensure_key_failed
if "!_KEY:~63,1!"=="" goto :ensure_key_failed
if not "!_KEY:~64!"=="" goto :ensure_key_failed
for /f "delims=0123456789abcdef" %%X in ("!_KEY!") do goto :ensure_key_failed
type nul > "!_EK!"
if errorlevel 1 goto :ensure_key_failed
set "_SID="
for /f "tokens=2 delims=," %%S in ('whoami /user /fo csv /nh 2^>nul') do set "_SID=%%~S"
if not defined _SID goto :ensure_key_acl_failed
icacls "!_EK!" /grant:r "*!_SID!:F" >nul 2>&1
if errorlevel 1 goto :ensure_key_acl_failed
icacls "!_EK!" /inheritance:r >nul 2>&1
if errorlevel 1 goto :ensure_key_acl_failed
(echo !_KEY!)>"!_EK!"
if errorlevel 1 goto :ensure_key_failed
set "_KEY="
echo.
echo ==========================================================================
echo   Encryption key created: !CD!\secrets\blackvault_encryption_key
echo.
echo   BACK THIS FILE UP. Without it your serial numbers and NFA records cannot be recovered.
echo.
echo   Keep a copy somewhere other than this machine ^(a password manager, a USB
echo   drive^). Anyone with this file AND your database can read those records.
echo ==========================================================================
echo.
exit /b 0
:ensure_key_unreadable
echo ERROR: the BLACKVAULT_ENCRYPTION_KEY line in .env could not be read, so this script
echo        cannot tell whether an encryption key is already set. No key file was
echo        created: a second, different key would stop the app from starting.
exit /b 1
:ensure_key_malformed
echo ERROR: BLACKVAULT_ENCRYPTION_KEY in .env is not 64 hex characters, so the app would
echo        refuse to start. Correct the line, or remove it to have a key file
echo        created. No key file was created.
exit /b 1
:ensure_key_acl_failed
echo ERROR: could not restrict the key file to your user account with icacls.
echo        Refusing to write key material to an unhardened file.
:ensure_key_failed
set "_KEY="
if exist "!_EK!" for %%F in ("!_EK!") do if %%~zF EQU 0 del /f /q "!_EK!"
echo ERROR: could not create the encryption key file secrets\blackvault_encryption_key.
exit /b 1

:: ════════════════════════════════════════════════════════════
:: Published images. These mirror scripts/image-ref.sh, which install.sh and
:: update.sh source; install.bat and update.bat carry identical copies
:: (scripts/bat-shared-subroutines.test.ts): change all three together.
:: ════════════════════════════════════════════════════════════

:: :line_branch VAR - the branch an install on the line named in VAR checks
:: out, in LINE_BRANCH: latest = master, develop = develop; undefined for
:: anything else (letter case counts). Mirrors bv_line_branch.
:line_branch
set "LINE_BRANCH="
set "_LB=!%~1!"
if "!_LB!"=="latest" set "LINE_BRANCH=master"
if "!_LB!"=="develop" set "LINE_BRANCH=develop"
set "_LB="
goto :eof

:: :branch_rev VAR - in BRANCH_REV, the commit a switch to the branch named in
:: VAR lands on: origin's copy when there is one (install.bat and update.bat
:: call this right after a clone or a pull, so it is current), else the local
:: branch. errorlevel 1, BRANCH_REV undefined, when neither exists. Mirrors
:: bv_branch_rev. `~0` takes the commit (as ^{commit} does in the .sh, a
:: character batch would eat here).
:branch_rev
set "BRANCH_REV="
set "_BR=!%~1!"
for /f "usebackq delims=" %%R in (`git rev-parse -q --verify "refs/remotes/origin/!_BR!~0" 2^>nul`) do set "BRANCH_REV=%%R"
if not defined BRANCH_REV for /f "usebackq delims=" %%R in (`git rev-parse -q --verify "refs/heads/!_BR!~0" 2^>nul`) do set "BRANCH_REV=%%R"
set "_BR="
if not defined BRANCH_REV exit /b 1
exit /b 0

:: :branch_ready VAR - errorlevel 0 when the commit :branch_rev finds for the
:: branch named in VAR has scripts/image-ref.sh, i.e. that branch's own
:: install and update scripts run published images. A branch from before
:: image installs (or one that does not exist) is not switched to:
:: errorlevel 1. Mirrors bv_branch_ready.
:branch_ready
call :branch_rev %~1
if errorlevel 1 exit /b 1
git cat-file -e "!BRANCH_REV!:scripts/image-ref.sh" >nul 2>&1
if errorlevel 1 exit /b 1
exit /b 0

:: :image_tag VAR - the published image of the commit named in VAR (a sha or
:: HEAD): IMAGE_TAG=<calver>-<sha7> and IMAGE_REF=<repository>:<tag>; both
:: undefined, errorlevel 1, when the commit or its date cannot be read.
:: Mirrors bv_image_tag and bv_image_ref: calver is the COMMIT date in UTC,
:: YYYY.M.D with no leading zeros (calverForDate in src/lib/version.ts). The
:: date is read as the committer timestamp (seconds since 1970) and turned
:: into a UTC date by PowerShell, so neither this machine's time zone nor
:: the committer's can change it. BV_IMAGE_REPO replaces the repository, as
:: in image-ref.sh.
:image_tag
set "IMAGE_TAG="
set "IMAGE_REF="
set "_IT_SHA="
set "_IT_DAY="
set "BV_IT_CT="
set "_IT_REV=!%~1!"
if not defined _IT_REV exit /b 1
for /f "usebackq tokens=1,2" %%Q in (`git log -1 "--format=%%H %%ct" "!_IT_REV!" -- 2^>nul`) do (set "_IT_SHA=%%Q"& set "BV_IT_CT=%%R")
if not defined _IT_SHA exit /b 1
if not defined BV_IT_CT exit /b 1
for /f "usebackq delims=" %%D in (`powershell -NoProfile -NonInteractive -Command "$d = [DateTimeOffset]::FromUnixTimeSeconds([long]$env:BV_IT_CT).UtcDateTime; '{0}.{1}.{2}' -f $d.Year, $d.Month, $d.Day" 2^>nul`) do set "_IT_DAY=%%D"
set "BV_IT_CT="
if not defined _IT_DAY exit /b 1
set "IMAGE_TAG=!_IT_DAY!-!_IT_SHA:~0,7!"
set "IMAGE_REF=ghcr.io/doomcrewinc/blackvaultarmory:!IMAGE_TAG!"
if defined BV_IMAGE_REPO set "IMAGE_REF=!BV_IMAGE_REPO!:!IMAGE_TAG!"
exit /b 0

:: :image_published VAR - is the image named in VAR (<repository>:<tag>)
:: published? Mirrors bv_image_published. errorlevel 0: the tag is a manifest
:: list holding linux/amd64 AND linux/arm64. 1: absent (404), or present
:: without both platforms (a half-pushed image is not published). 2: cannot
:: tell - token failure, 5xx, 429, network error, bad JSON, or no curl.exe or
:: PowerShell; the reason is on stderr.
:: Registry access is anonymous: a pull token from <registry>/token, then GET
:: /v2/<repository>/manifests/<tag>, both with curl.exe (part of Windows 10
:: and later); PowerShell reads the JSON (ConvertFrom-Json). The token goes to
:: curl.exe as a config line in a file (-K <file>), never on a command line;
:: the file is written without a BOM (PowerShell's pipe to a native program
:: adds one, which curl.exe rejects). That file and the two responses are
:: kept in a folder of their own under TEMP, removed afterwards. BV_REGISTRY_URL replaces https://ghcr.io and
:: BV_CURL_TIMEOUT the 20 seconds allowed per request, as in image-ref.sh.
:image_published
set "BV_IP_REF=!%~1!"
set "BV_IP_BASE=https://ghcr.io"
if defined BV_REGISTRY_URL set "BV_IP_BASE=!BV_REGISTRY_URL!"
set "BV_IP_TMAX=20"
if defined BV_CURL_TIMEOUT set "BV_IP_TMAX=!BV_CURL_TIMEOUT!"
powershell -NoProfile -NonInteractive -Command "$ErrorActionPreference = 'Stop'; function BvErr($m) { [Console]::Error.WriteLine('image-ref: ' + $m) }; function BvText($p) { if (Test-Path -LiteralPath $p) { ([IO.File]::ReadAllText($p)).Trim() } else { '' } }; function BvCheck($d) { $ref = $env:BV_IP_REF; $i = $ref.LastIndexOf(':'); if ($i -lt 1) { BvErr ('not an image reference: ' + $ref); return 2 }; $name = $ref.Substring(0, $i); $tag = $ref.Substring($i + 1); $repo = $name.Substring($name.IndexOf('/') + 1); $base = $env:BV_IP_BASE; $tmax = $env:BV_IP_TMAX; $tok = Join-Path $d 'token'; $man = Join-Path $d 'manifest'; $err = Join-Path $d 'err'; $code = & curl.exe -sS --stderr $err --max-time $tmax -o $tok -w '%%{http_code}' ($base + '/token?scope=repository:' + $repo + ':pull'); if ($LASTEXITCODE -ne 0) { BvErr ('registry unreachable: ' + (BvText $err)); return 2 }; if ($code -ne '200') { BvErr ('token request failed: HTTP ' + $code); return 2 }; $token = $null; try { $j = [IO.File]::ReadAllText($tok) | ConvertFrom-Json; $token = $j.token; if (-not $token) { $token = $j.access_token } } catch { $token = $null }; if (-not $token) { BvErr 'token response had no token'; return 2 }; $q = [string][char]34; $cfg = Join-Path $d 'auth'; [IO.File]::WriteAllText($cfg, ('header = ' + $q + 'Authorization: Bearer ' + $token + $q + [char]10), [Text.UTF8Encoding]::new($false)); $code = & curl.exe -sS --stderr $err --max-time $tmax -o $man -w '%%{http_code}' -K $cfg -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json' ($base + '/v2/' + $repo + '/manifests/' + $tag); if ($LASTEXITCODE -ne 0) { BvErr ('registry unreachable: ' + (BvText $err)); return 2 }; if ($code -eq '404') { return 1 }; if ($code -ne '200') { BvErr ('manifest request failed: HTTP ' + $code); return 2 }; $m = $null; try { $m = [IO.File]::ReadAllText($man) | ConvertFrom-Json } catch { $m = $null }; if ($null -eq $m) { BvErr 'manifest response was not JSON'; return 2 }; $a = @($m.manifests | Where-Object { $_.platform -and $_.platform.os -eq 'linux' } | ForEach-Object { $_.platform.architecture }); if (($a -contains 'amd64') -and ($a -contains 'arm64')) { return 0 }; return 1 }; $d = Join-Path ([IO.Path]::GetTempPath()) ('blackvault-image-' + [guid]::NewGuid().ToString('N')); $r = 2; try { New-Item -ItemType Directory -Path $d | Out-Null; $r = BvCheck $d } catch { BvErr $_.Exception.Message }; Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue; exit $r"
set "_IP_RC=!errorlevel!"
set "BV_IP_REF="
set "BV_IP_BASE="
set "BV_IP_TMAX="
if "!_IP_RC!"=="0" exit /b 0
if "!_IP_RC!"=="1" exit /b 1
exit /b 2

:: :monotonic_seconds - SECS: whole seconds on a clock that only moves
:: forward (the performance counter, counted from boot), to measure a wait.
:monotonic_seconds
set "SECS=0"
for /f "usebackq delims=" %%S in (`powershell -NoProfile -NonInteractive -Command "[long]([Diagnostics.Stopwatch]::GetTimestamp() / [Diagnostics.Stopwatch]::Frequency)" 2^>nul`) do set "SECS=%%S"
goto :eof

:: :wait_for_image VAR WAIT INTERVAL - polls :image_published for the image
:: named in VAR every INTERVAL seconds for up to WAIT seconds, one progress
:: line per poll on stderr, and always polls at least once. Mirrors
:: bv_wait_for_image. errorlevel 0: published. 1: the window ended with the
:: image absent (at least one poll got a definite answer). 2: every poll in
:: the window failed. The pause between polls is a ping of this machine:
:: `timeout` refuses to run when the input is redirected.
:wait_for_image
set "_WI_REF=!%~1!"
set /a "_WI_WAIT=%~2"
set /a "_WI_INT=%~3"
set "_WI_POLLS=0"
set "_WI_ANSWERED="
call :monotonic_seconds
set "_WI_START=!SECS!"
:wait_for_image_poll
set /a _WI_POLLS+=1
call :image_published _WI_REF
set "_WI_RC=!errorlevel!"
if "!_WI_RC!"=="0" (echo image-ref: poll !_WI_POLLS!: !_WI_REF! is published)>&2
if "!_WI_RC!"=="0" exit /b 0
if "!_WI_RC!"=="1" set "_WI_ANSWERED=1"
if "!_WI_RC!"=="1" (echo image-ref: poll !_WI_POLLS!: !_WI_REF! not published yet)>&2
if "!_WI_RC!"=="2" (echo image-ref: poll !_WI_POLLS!: could not check !_WI_REF!)>&2
call :monotonic_seconds
set /a "_WI_LEFT=_WI_WAIT - (SECS - _WI_START) - _WI_INT"
if !_WI_LEFT! LSS 0 goto :wait_for_image_done
set /a "_WI_PINGS=_WI_INT + 1"
if !_WI_INT! GTR 0 ping -n !_WI_PINGS! 127.0.0.1 >nul
goto :wait_for_image_poll
:wait_for_image_done
if defined _WI_ANSWERED exit /b 1
exit /b 2

:: :pull_or_build VAR - gets the app image named in VAR ready; starts nothing
:: and writes nothing to .env. Mirrors bv_pull_or_build. Waits for the image
:: to be published (BV_IMAGE_WAIT_S, default 1500 seconds, polled every
:: BV_IMAGE_WAIT_INTERVAL_S, default 15), then runs `%COMPOSE% pull
:: blackvault` with BLACKVAULT_IMAGE set to it in this process only (a
:: variable in the environment wins over .env in Compose, so .env can keep
:: the image that runs now). When the image did not appear, could not be
:: checked or could not be pulled, it says which and asks whether to build
:: locally (default no). A missing curl.exe or PowerShell is named, and
:: nothing is polled. Yes: `%COMPOSE% build` of blackvault:local (the default
:: docker-compose.yml gives BLACKVAULT_IMAGE), for this run only:
:: BLACKVAULT_SOURCE stays image, so the next update pins and pulls again.
:: errorlevel 0: the image is there. BV_UP_IMAGE is the image to start: the
:: caller sets BLACKVAULT_IMAGE to it for `%COMPOSE% up -d --no-build`, then
:: calls :record_image once that start succeeded. BV_BUILT is 1 after a
:: local build, undefined after a pull. errorlevel 1: stopped, or the build
:: failed. Needs COMPOSE and :prompt_yes_no.
:pull_or_build
set "_PB_REF=!%~1!"
set "BV_UP_IMAGE="
set "BV_BUILT="
set "_PB_WAIT=1500"
if defined BV_IMAGE_WAIT_S set "_PB_WAIT=!BV_IMAGE_WAIT_S!"
set "_PB_INT=15"
if defined BV_IMAGE_WAIT_INTERVAL_S set "_PB_INT=!BV_IMAGE_WAIT_INTERVAL_S!"
set /a "_PB_MIN=_PB_WAIT / 60"
set "_PB_MISSING="
where curl.exe >nul 2>&1
if errorlevel 1 set "_PB_MISSING=curl.exe"
where powershell.exe >nul 2>&1
if errorlevel 1 set "_PB_MISSING=!_PB_MISSING! powershell.exe"
if defined _PB_MISSING goto :pull_or_build_missing
echo Waiting for the image !_PB_REF! (up to !_PB_MIN! minutes)...
call :wait_for_image _PB_REF !_PB_WAIT! !_PB_INT!
set "_PB_RC=!errorlevel!"
if "!_PB_RC!"=="0" goto :pull_or_build_pull
set "_PB_WHY=Could not check the registry for !_PB_REF! (see above)."
if "!_PB_RC!"=="1" set "_PB_WHY=The image !_PB_REF! is not published yet (waited !_PB_MIN! minutes)."
goto :pull_or_build_ask
:pull_or_build_pull
echo Pulling !_PB_REF!...
set "BLACKVAULT_IMAGE=!_PB_REF!"
%COMPOSE% pull blackvault
set "_PB_RC=!errorlevel!"
set "BLACKVAULT_IMAGE="
set "_PB_WHY=Could not pull !_PB_REF! (see above)."
if not "!_PB_RC!"=="0" goto :pull_or_build_ask
set "BV_UP_IMAGE=!_PB_REF!"
exit /b 0
:pull_or_build_missing
set "_PB_WHY=Could not check the registry for !_PB_REF!."
:pull_or_build_ask
echo.
echo !_PB_WHY!
if defined _PB_MISSING for %%T in (!_PB_MISSING!) do echo %%T is not installed. Install it and run this again to use the published image.
set "YN_Q=Build locally instead?"
call :prompt_yes_no n
if "!YN!"=="y" goto :pull_or_build_build
echo Stopped. Nothing was started.
exit /b 1
:pull_or_build_build
echo Building BlackVault image (this may take a few minutes)...
echo This build is for this run only: the next update uses the published image again.
set "BLACKVAULT_IMAGE=blackvault:local"
%COMPOSE% build
set "_PB_RC=!errorlevel!"
set "BLACKVAULT_IMAGE="
if not "!_PB_RC!"=="0" exit /b 1
set "BV_UP_IMAGE=blackvault:local"
set "BV_BUILT=1"
exit /b 0

:: :record_image VAR - after a successful start of what :pull_or_build got:
:: .env gets BLACKVAULT_IMAGE=<the image named in VAR> after a pull (left as
:: it is when it already says that), and loses its BLACKVAULT_IMAGE line
:: after a local build, so Compose's default, the local build, is what a
:: later `docker compose up -d` starts. Mirrors bv_record_image and
:: bv_record_image_failed: errorlevel 1, after an ERROR saying what .env
:: should hold so it can be fixed by hand, when .env could not be written.
:record_image
set "_RI_REF=!%~1!"
call :env_value BLACKVAULT_IMAGE >nul
if defined BV_BUILT goto :record_image_built
if "!_EV!"=="!_RI_REF!" exit /b 0
call :set_env_value BLACKVAULT_IMAGE _RI_REF
if not errorlevel 1 exit /b 0
echo ERROR: could not write BLACKVAULT_IMAGE=!_RI_REF! to .env. Set it by hand.
exit /b 1
:record_image_built
if not defined _EV_SET exit /b 0
call :remove_env_value BLACKVAULT_IMAGE
if not errorlevel 1 exit /b 0
echo ERROR: could not remove BLACKVAULT_IMAGE from .env. Remove that line by hand.
exit /b 1

:: :remove_env_value KEY - drop every KEY= line from .env and keep the
:: previous file as .env.bak. Mirrors remove_env_value in
:: scripts/public-url-prompts.sh. Every other line is kept byte for byte,
:: read and written as Latin-1 as :set_env_value does, and the file is
:: truncated rather than replaced, so its ACL is kept. The key reaches
:: PowerShell through the environment. errorlevel 1 when .env could not be
:: backed up or rewritten.
:remove_env_value
copy /y ".env" ".env.bak" >nul
if errorlevel 1 exit /b 1
set "BV_KEY=%~1"
powershell -NoProfile -NonInteractive -Command "$ErrorActionPreference = 'Stop'; $e = [Text.Encoding]::GetEncoding(28591); $p = Join-Path (Get-Location) '.env'; $t = [IO.File]::ReadAllText($p, $e); $t = [regex]::Replace($t, '(?m)^' + [regex]::Escape($env:BV_KEY) + '=[^\n]*(\n|$)', ''); [IO.File]::WriteAllText($p, $t, $e)"
set "_REV_FAILED="
if errorlevel 1 set "_REV_FAILED=1"
set "BV_KEY="
if defined _REV_FAILED exit /b 1
exit /b 0

:: :clear_eol_only_change - mirrors clear_bat_eol_only_changes in update.sh
:: (change them together). Runs right before `git pull`.
:: Releases before this one stored install.bat and update.bat with CRLF in
:: the index while .gitattributes says `text eol=crlf`, so Git reports both
:: as modified on every checkout and a pull that changes them aborts with
:: "Your local changes ... would be overwritten". When the ONLY difference is
:: line endings (`git diff --ignore-cr-at-eol` finds none), Git is made to
:: re-check the two files byte for byte (a temporary `-text` in
:: .git\info\attributes, then `git update-index --refresh`), which records
:: them as unchanged: they ARE the committed bytes. No file is rewritten -
:: cmd.exe is reading this one. Real local edits are left alone.
::
:: The override must never outlive this run (left behind, every later
:: checkout writes the .bat files with LF). Each added line carries the
:: marker attribute `blackvault-update` (Git rejects a line with a trailing
:: `#` comment and ignores it whole); every copy/move is checked and a
:: failure restores; and every run first strips marked lines left by a run
:: that could not restore (Ctrl-C answered Y at "Terminate batch job").
:: First, :pull_gate decides whether this run pulls at all; when it does not,
:: there is nothing to clear.
:clear_eol_only_change
call :pull_gate
if defined BV_SKIP_PULL goto :eof
git rev-parse --git-dir >nul 2>&1
if errorlevel 1 goto :eof
set "_GA="
for /f "usebackq delims=" %%P in (`git rev-parse --git-path info/attributes`) do set "_GA=%%P"
if not defined _GA goto :eof
set "_GA=!_GA:/=\!"
call :heal_eol_override
git diff --quiet -- install.bat update.bat >nul 2>&1
if not errorlevel 1 goto :eof
git diff --ignore-cr-at-eol --quiet -- install.bat update.bat >nul 2>&1
if errorlevel 1 (
  echo Note: install.bat or update.bat has local edits; they are left alone.
  goto :eof
)
echo Clearing a line-ending-only difference in install.bat / update.bat before pulling...
for %%D in ("!_GA!") do if not exist "%%~dpD" mkdir "%%~dpD" 2>nul
set "_GA_BAK="
if not exist "!_GA!" goto :eol_override_add
copy /y "!_GA!" "!_GA!.blackvault-update" >nul 2>&1
if errorlevel 1 (
  echo WARNING: could not back up .git\info\attributes, so the line-ending fix is skipped.
  if exist "!_GA!.blackvault-update" del /f /q "!_GA!.blackvault-update" >nul 2>&1
  goto :eof
)
set "_GA_BAK=!_GA!.blackvault-update"
:: An existing file without a final newline: start our lines on a new one.
set "_GA_NL=0"
set "BV_GA_PATH=!_GA!"
for /f "usebackq delims=" %%L in (`powershell -NoProfile -NonInteractive -Command "$b = [IO.File]::ReadAllBytes($env:BV_GA_PATH); if ($b.Length -gt 0 -and $b[-1] -ne 10) { '1' } else { '0' }" 2^>nul`) do set "_GA_NL=%%L"
set "BV_GA_PATH="
if "!_GA_NL!"=="1" (
  (echo.)>>"!_GA!" || goto :eol_override_restore
)
:eol_override_add
(echo install.bat -text blackvault-update)>>"!_GA!" || goto :eol_override_restore
(echo update.bat -text blackvault-update)>>"!_GA!" || goto :eol_override_restore
:: The file must be older than the index Git writes next, or Git treats it
:: as "racily clean" and compares it again with the normal attributes.
ping -n 2 127.0.0.1 >nul
git update-index -q --refresh >nul 2>&1
:eol_override_restore
if defined _GA_BAK (
  move /y "!_GA_BAK!" "!_GA!" >nul 2>&1
  if errorlevel 1 echo WARNING: could not restore .git\info\attributes from its backup.
) else (
  if exist "!_GA!" del /f /q "!_GA!" >nul 2>&1
)
:: Whatever happened above, no marked line may survive.
call :heal_eol_override
goto :eof

:: :heal_eol_override - removes override lines (marked blackvault-update)
:: and backups that an interrupted run left behind. Needs _GA.
:heal_eol_override
if exist "!_GA!.blackvault-update" del /f /q "!_GA!.blackvault-update" >nul 2>&1
if not exist "!_GA!" goto :eof
findstr /l /c:" blackvault-update" "!_GA!" >nul 2>&1
if errorlevel 1 goto :eof
echo Removing a line-ending override left in .git\info\attributes by an interrupted update...
findstr /v /l /c:" blackvault-update" "!_GA!" > "!_GA!.blackvault-heal" 2>nul
for %%F in ("!_GA!.blackvault-heal") do if %%~zF EQU 0 (
  del /f /q "!_GA!.blackvault-heal" >nul 2>&1
  del /f /q "!_GA!" >nul 2>&1
  goto :eof
)
move /y "!_GA!.blackvault-heal" "!_GA!" >nul 2>&1
if errorlevel 1 echo WARNING: could not clean .git\info\attributes; delete its lines ending in blackvault-update by hand.
goto :eof

:: :pull_gate - decides, right before `git pull`, whether this run pulls.
:: Mirrors update.sh, which pulls only on its first run, and not on a
:: detached HEAD. The lines from the landing pad through `git pull` cannot
:: change (older update.bat copies resume in them by byte offset), so the
:: pull is skipped by making the `git rev-parse --git-dir` check above it
:: fail: GIT_DIR is pointed at a folder that does not exist (a GIT_DIR set in
:: the console is kept in BV_SAVED_GIT_DIR), and :rebuild, where that check
:: jumps to, puts it back before any other git command. Sets BV_SKIP_PULL
:: when the pull is skipped, and BV_PULL_FROM_SHA to the commit checked out
:: before the pull. Not pulled:
::   - the run started over after a line switch (BLACKVAULT_UPDATE_REEXEC):
::     the first run pulled;
::   - a detached HEAD (a commit checked out on purpose);
::   - a BLACKVAULT_LINE, BLACKVAULT_SOURCE or BLACKVAULT_IMAGE line that
::     :env_value refuses, or a BLACKVAULT_LINE that is not a line: the update
::     stops at :rebuild, and the checkout is as it was.
:pull_gate
set "BV_SKIP_PULL="
set "BV_PULL_FROM_SHA="
git rev-parse --git-dir >nul 2>&1
if errorlevel 1 goto :eof
if defined BLACKVAULT_UPDATE_REEXEC goto :pull_gate_reexec
for /f "usebackq delims=" %%H in (`git rev-parse HEAD 2^>nul`) do set "BV_PULL_FROM_SHA=%%H"
git symbolic-ref -q HEAD >nul 2>&1
if errorlevel 1 goto :pull_gate_detached
call :env_value BLACKVAULT_LINE >nul
if defined _EV_BAD goto :pull_gate_skip
set "LINE_BRANCH="
if defined _EV call :line_branch _EV
if defined _EV if not defined LINE_BRANCH goto :pull_gate_skip
call :env_value BLACKVAULT_SOURCE >nul
if defined _EV_BAD goto :pull_gate_skip
call :env_value BLACKVAULT_IMAGE >nul
if defined _EV_BAD goto :pull_gate_skip
goto :eof
:pull_gate_reexec
echo Running the updated update.bat.
echo.
goto :pull_gate_skip
:pull_gate_detached
echo Note: this checkout is on a detached HEAD; it is not pulled and stays on this commit.
echo.
:pull_gate_skip
set "BV_SKIP_PULL=1"
set "BV_SAVED_GIT_DIR=!GIT_DIR!"
set "BV_NO_PULL_GIT_DIR=!CD!\.git\blackvault-update-no-pull"
set "GIT_DIR=!BV_NO_PULL_GIT_DIR!"
goto :eof

:: :ref_tag VAR - REF_TAG: the tag of the image reference named in VAR (the
:: text after its last colon; a registry host may carry a port).
:ref_tag
set "REF_TAG=!%~1!"
:ref_tag_again
if "!REF_TAG::=!"=="!REF_TAG!" goto :eof
set "REF_TAG=!REF_TAG:*:=!"
goto :ref_tag_again
