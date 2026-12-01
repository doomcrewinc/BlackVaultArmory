@echo off
:: Mirrors install.sh. :provider_from_env and :check_postgres_env (bottom of
:: this file) mirror scripts/compose-provider.sh, which install.sh and
:: update.sh source. Batch cannot source a shell script, so the logic is
:: duplicated here and in update.bat: change scripts/compose-provider.sh and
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

echo ╔══════════════════════════════════════════╗
echo ║      BlackVault — Setup Wizard           ║
echo ╚══════════════════════════════════════════╝
echo.

:: Start from a clean slate: never pick these up from the parent shell.
:: The BLACKVAULT_* keys are cleared too, so docker compose (a child of this
:: script) only ever gets them from .env.
set "BLACKVAULT_DATABASE_URL="
set "BLACKVAULT_DB_PROVIDER="
set "BLACKVAULT_POSTGRES_PASSWORD="
set "BLACKVAULT_IMAGE="
set "DATA_DIR="
set "PORT="
set "DB_PROVIDER="
set "POSTGRES_PASSWORD="
set "ENV_DATA_DIR="
set "ENV_PORT="
set "ENV_ACL_FAILED="
set "ENV_WRITE_FAILED="
set "EXISTING_SOURCE="
set "EXISTING_IMAGE="
set "SOURCE=build"
set "LINE="
set "IMAGE_REF="

:: ── Prerequisites check ─────────────────────────────────────
where docker >nul 2>&1
if errorlevel 1 (
  echo ERROR: Docker is not installed or not in your PATH.
  echo        Install Docker Desktop from https://www.docker.com/products/docker-desktop/
  pause
  exit /b 1
)

:: Docker Compose v2.20+ (docker-compose.yml needs it). Stops before
:: anything is written when it is missing or older.
call :require_compose
if not defined COMPOSE goto :compose_too_old

:: ── Check for existing .env (already configured) ─────────────
:: Mirrors install.sh: start with the existing .env only when its data is
:: actually there. Otherwise fall through to the wizard.
if not exist ".env" goto :check_legacy_env
echo Existing .env found - BlackVault is already configured.
echo To reconfigure, delete .env and re-run this script.
echo.
call :read_env
call :provider_from_env
:: A line that cannot be read is not "no data here": going on to the wizard
:: would write a new .env over it.
if defined ENV_UNREADABLE goto :env_unreadable
if "!DB_PROVIDER!"=="unreadable" goto :env_unreadable
if not defined ENV_DATA_DIR goto :check_legacy_env
set "EXISTING_OK="
if /i "!DB_PROVIDER!"=="sqlite" (
  if exist "!ENV_DATA_DIR!\db\vault.db" set "EXISTING_OK=1"
) else (
  call :is_dir "!ENV_DATA_DIR!\postgres"
  if defined IS_DIR set "EXISTING_OK=1"
)
if not defined EXISTING_OK goto :check_legacy_env
echo Your data is at: !ENV_DATA_DIR! (!DB_PROVIDER!)
if /i not "!DB_PROVIDER!"=="sqlite" call :check_postgres_env
:: The mode recorded in .env is kept: image mode pulls the image .env names
:: (:pull_or_build); absent or build builds. Both lines are checked before
:: anything is written. As install.sh.
call :env_value BLACKVAULT_SOURCE
set "EXISTING_SOURCE=!_EV!"
if defined _EV_BAD goto :env_unreadable
if not "!EXISTING_SOURCE!"=="image" goto :existing_key
call :env_value BLACKVAULT_IMAGE
set "EXISTING_IMAGE=!_EV!"
if defined _EV_BAD goto :env_unreadable
:existing_key
:: This image refuses to start without the field-encryption key; an
:: existing key is never touched.
call :ensure_encryption_key
if errorlevel 1 goto :key_failed
:: Image mode with no BLACKVAULT_IMAGE: the last update built locally (the
:: image was not published yet), and that build is started as it is. With
:: no local build to start (a first install that stopped at "Build locally
:: instead?", or a removed image), the image of the checked-out commit is
:: pinned and pulled as below, so Compose does not build one the user did
:: not ask for. As install.sh.
if defined EXISTING_IMAGE goto :existing_pull
if not "!EXISTING_SOURCE!"=="image" goto :existing_start
docker image inspect blackvault:local >nul 2>&1
if not errorlevel 1 goto :existing_start
set "_HEAD="
if exist ".git" for /f "usebackq delims=" %%H in (`git rev-parse HEAD 2^>nul`) do set "_HEAD=%%H"
if not defined _HEAD goto :existing_no_image
call :image_tag _HEAD
if errorlevel 1 goto :existing_no_image
set "EXISTING_IMAGE=!IMAGE_REF!"
echo No local build to start: using the published image of this checkout.
:existing_pull
echo Image: !EXISTING_IMAGE!
call :pull_or_build EXISTING_IMAGE
if errorlevel 1 goto :image_stopped
echo Starting with existing configuration...
set "BLACKVAULT_IMAGE=!BV_UP_IMAGE!"
%COMPOSE% up -d --no-build
if errorlevel 1 goto :compose_failed
set "BLACKVAULT_IMAGE="
call :record_image EXISTING_IMAGE
if errorlevel 1 goto :image_stopped
goto :summary_existing
:existing_start
:: Build mode, or image mode starting its local build: the local build
:: tag, even when .env still names a published image.
echo Starting with existing configuration...
set "BLACKVAULT_IMAGE=blackvault:local"
%COMPOSE% up -d
if errorlevel 1 goto :compose_failed
goto :summary_existing

:: ── Check for legacy .blackvault.env (migrate it) ────────────
:check_legacy_env
set "DB_PROVIDER="
if exist ".env" goto :line_and_image
if not exist ".blackvault.env" goto :line_and_image
echo Found legacy config file: .blackvault.env
echo Migrating to .env (Docker reads .env automatically)...
copy /Y ".blackvault.env" ".env" >nul
if errorlevel 1 (
  echo ERROR: could not copy .blackvault.env to .env.
  pause
  exit /b 1
)
echo Migrated. Original .blackvault.env kept as backup.
echo.
call :read_env
if defined ENV_UNREADABLE goto :env_unreadable
if not defined ENV_DATA_DIR goto :line_and_image
if not exist "!ENV_DATA_DIR!\db\vault.db" goto :line_and_image
:: Legacy configs predate PostgreSQL support: they are always SQLite, and a
:: .env with no COMPOSE_PROFILES line runs SQLite on the one compose file.
set "DB_PROVIDER=sqlite"
echo Found your existing database at: !ENV_DATA_DIR!
call :ensure_encryption_key
if errorlevel 1 goto :key_failed
echo Rebuilding with existing configuration (SQLite)...
%COMPOSE% build
if errorlevel 1 goto :compose_failed
%COMPOSE% up -d
if errorlevel 1 goto :compose_failed
echo.
echo Update complete. Your data is unchanged.
goto :summary_existing

:: ── Line and image (new installs) ────────────────────────────
:: Mirrors install.sh. A git checkout runs the published image of its own
:: commit: the line picks the branch, the branch's HEAD picks the image. A
:: ZIP install (no .git), or one with no git on PATH, builds from source. An
:: install found above kept its mode and has ended.
:: The branch is switched before anything is written. `git switch` replaces
:: this file, and cmd.exe reads a running batch file by byte offset, so the
:: switch, the run of the switched-in install.bat (with the line passed in
:: BLACKVAULT_INSTALL_LINE, so it is not asked twice) and the exit are ONE
:: parenthesised block: cmd.exe reads a block whole before it runs it, so
:: no byte of the replaced file is read after the switch.
:: Two cases stay on the checked-out commit: a detached HEAD (a commit chosen
:: on purpose), and a line whose branch has no scripts/image-ref.sh yet (it
:: predates image installs, so its install.bat would build from source).
:: The line is written to .env either way.
:line_and_image
set "SOURCE=build"
set "LINE="
set "IMAGE_REF="
set "CURRENT_BRANCH="
if not exist ".git" goto :line_done
where git >nul 2>&1
if errorlevel 1 goto :line_no_git
git rev-parse --is-inside-work-tree >nul 2>&1
if errorlevel 1 goto :line_no_git
if defined BLACKVAULT_INSTALL_LINE (set "LINE=!BLACKVAULT_INSTALL_LINE!") else call :install_line_prompt
set "BLACKVAULT_INSTALL_LINE="
call :line_branch LINE
if not defined LINE_BRANCH goto :line_unknown
for /f "usebackq delims=" %%B in (`git symbolic-ref -q --short HEAD 2^>nul`) do set "CURRENT_BRANCH=%%B"
if defined CURRENT_BRANCH goto :line_on_branch
echo Note: this checkout is on a detached HEAD; it stays on this commit.
goto :line_pin
:line_on_branch
if "!CURRENT_BRANCH!"=="!LINE_BRANCH!" goto :line_pin
call :branch_ready LINE_BRANCH
if not errorlevel 1 goto :line_switch
echo WARNING: the !LINE! line is not ready yet: !LINE_BRANCH! has no image installs.
echo          Staying on !CURRENT_BRANCH! and installing its image.
goto :line_pin
:line_switch
git diff --quiet >nul 2>&1
if errorlevel 1 goto :line_dirty
git diff --cached --quiet >nul 2>&1
if errorlevel 1 goto :line_dirty
set "BLACKVAULT_INSTALL_LINE=!LINE!"
(
  git switch -q "!LINE_BRANCH!"
  if errorlevel 1 (
    echo ERROR: could not switch to !LINE_BRANCH! ^(see above^). Nothing was changed.
    pause
    exit /b 1
  )
  echo Switched to !LINE_BRANCH!. Restarting the installer from it...
  echo.
  call "%~nx0" %*
  exit /b !errorlevel!
)
:line_pin
set "_HEAD="
for /f "usebackq delims=" %%H in (`git rev-parse HEAD 2^>nul`) do set "_HEAD=%%H"
call :image_tag _HEAD
if errorlevel 1 goto :line_no_image
set "SOURCE=image"
set "_CHECKOUT=!CURRENT_BRANCH!"
if not defined _CHECKOUT set "_CHECKOUT=detached HEAD"
echo Line: !LINE!. Checkout: !_CHECKOUT!. Image: !IMAGE_REF!
goto :line_done
:line_no_git
echo Note: git was not found, so BlackVault will be built from source.
:line_done

:: ── Detect data in legacy locations ──────────────────────────
:detect_legacy_data
set "LEGACY_DATA="
if exist "data\db\vault.db" set "LEGACY_DATA=!CD!\data"
if not defined LEGACY_DATA if exist "!USERPROFILE!\.blackvault\db\vault.db" set "LEGACY_DATA=!USERPROFILE!\.blackvault"
if not defined LEGACY_DATA goto :ask_data_dir
echo WARNING: Existing BlackVault data found at: !LEGACY_DATA!
echo    Would you like to keep using this location?
set "KEEP_INPUT="
set /p "KEEP_INPUT=   Keep existing data location? [Y/n]: "
if defined KEEP_INPUT set "KEEP_INPUT=!KEEP_INPUT:"=!"
if defined KEEP_INPUT set "KEEP_INPUT=!KEEP_INPUT: =!"
if not defined KEEP_INPUT set "KEEP_INPUT=Y"
if /i "!KEEP_INPUT:~0,1!"=="Y" (
  set "DATA_DIR=!LEGACY_DATA!"
  echo    Using existing data at: !DATA_DIR!
)

:: ── Data directory (if not already chosen) ───────────────────
:ask_data_dir
:: What is written to .env must be a line :env_value reads back as this very
:: folder (:check_data_dir). A kept folder that fails that stops here; a typed
:: one is asked for again, three times at most (`set /p` cannot tell the end
:: of input from an empty answer, so the retries are counted).
if not defined DATA_DIR goto :ask_data_dir_typed
call :check_data_dir
if defined DATA_DIR_OK goto :ask_port
echo ERROR: the path of that folder cannot be written to .env so that it is read
echo        back unchanged: it holds a $, an exclamation mark or a # after a space.
echo        Move the BlackVault folder to a path without those and run this
echo        script again. Nothing was changed.
pause
exit /b 1
:ask_data_dir_typed
set "DEFAULT_DATA=!CD!\data"
echo Where should BlackVault store its data?
echo   This folder will contain your database and uploaded images.
echo   Default: !DEFAULT_DATA!
set "DD_TRIES=0"
:ask_data_dir_again
set "DATA_DIR_INPUT="
set /p "DATA_DIR_INPUT=  Data directory [press Enter for default]: "
if defined DATA_DIR_INPUT set "DATA_DIR_INPUT=!DATA_DIR_INPUT:"=!"
if defined DATA_DIR_INPUT (set "DATA_DIR=!DATA_DIR_INPUT!") else set "DATA_DIR=!DEFAULT_DATA!"
:: Strip one trailing slash, but never from a drive root such as C:\
if "!DATA_DIR:~-1!"=="\" if not "!DATA_DIR:~-2!"==":\" set "DATA_DIR=!DATA_DIR:~0,-1!"
if "!DATA_DIR:~-1!"=="/" set "DATA_DIR=!DATA_DIR:~0,-1!"
call :check_data_dir
if defined DATA_DIR_OK goto :ask_port
echo   That folder cannot be used as typed: it would not be read back from .env
echo   as the same folder. Type the full path, with no $ and no exclamation mark
echo   in it and not starting with ~ (for example D:\BlackVault\data).
set "DATA_DIR="
set /a DD_TRIES+=1
if !DD_TRIES! GEQ 3 goto :data_dir_refused
goto :ask_data_dir_again

:: ── Port ─────────────────────────────────────────────────────
:ask_port
echo.
set "PORT_INPUT="
set /p "PORT_INPUT=Port to run BlackVault on [3000]: "
if defined PORT_INPUT set "PORT_INPUT=!PORT_INPUT:"=!"
if defined PORT_INPUT set "PORT_INPUT=!PORT_INPUT: =!"
if defined PORT_INPUT (set "PORT=!PORT_INPUT!") else set "PORT=3000"

:: ── Public URL, trusted proxies, direct access ────────────────
:: Mirrors install.sh and scripts/public-url-prompts.sh: change them together.
:: The app validates the URL authoritatively at startup; this is a shape check
:: to catch typos before a build.
::
:: End of input: the .sh prompt aborts when `read` hits EOF. `set /p` cannot
:: tell EOF from an empty line (both leave the variable unset and set
:: errorlevel 1), so a plain retry loop would spin forever once stdin is
:: exhausted. Three blank answers in a row abort instead: the same outcome
:: for a closed stdin, and a clear exit for someone who keeps pressing Enter.
echo.
echo Public URL: the address people open BlackVault at, normally your reverse
echo proxy's HTTPS address, e.g. https://vault.example.com
set "URL_BLANKS=0"
:ask_public_url
set "PUBLIC_URL="
set /p "PUBLIC_URL=Public URL: "
if defined PUBLIC_URL set "PUBLIC_URL=!PUBLIC_URL: =!"
if defined PUBLIC_URL set "PUBLIC_URL=!PUBLIC_URL:	=!"
if defined PUBLIC_URL (set "URL_BLANKS=0") else set /a URL_BLANKS+=1
if !URL_BLANKS! GEQ 3 goto :public_url_missing
call :valid_public_url PUBLIC_URL
if not errorlevel 1 goto :ask_trusted_proxies
echo   The URL must start with http:// or https:// and have no path, e.g. https://vault.example.com
goto :ask_public_url

:ask_trusted_proxies
call :prompt_trusted_proxies
set "DIRECT_ACCESS_INITIAL="
if defined TRUSTED_PROXIES goto :public_settings_done
echo.
echo No trusted proxy set. With direct access off, every connection to
echo BlackVault would be reset until you configure one.
set "YN_Q=Allow direct access until your proxy is set up?"
call :prompt_yes_no y
if "!YN!"=="y" set "DIRECT_ACCESS_INITIAL=on"
:public_settings_done

:: ── Database ─────────────────────────────────────────────────
:: Existing SQLite data that the user chose to keep defaults to SQLite, so the
:: installer never silently starts an empty PostgreSQL database beside it.
set "DB_DEFAULT=1"
if exist "!DATA_DIR!\db\vault.db" set "DB_DEFAULT=2"
echo.
echo Which database should BlackVault use?
echo   1) PostgreSQL - recommended (runs as a second container)
echo   2) SQLite     - single file, single container
if "!DB_DEFAULT!"=="2" (
  echo   Existing SQLite data found, so SQLite is the default.
  echo   To move it to PostgreSQL later, see "Moving from SQLite to PostgreSQL" in README.md.
)

:ask_db
set "DB_INPUT="
set "DB_PROVIDER="
set /p "DB_INPUT=Database [!DB_DEFAULT!]: "
if defined DB_INPUT set "DB_INPUT=!DB_INPUT:"=!"
if defined DB_INPUT set "DB_INPUT=!DB_INPUT: =!"
if not defined DB_INPUT set "DB_INPUT=!DB_DEFAULT!"
for %%V in (1 p postgres postgresql) do if /i "!DB_INPUT!"=="%%V" set "DB_PROVIDER=postgres"
for %%V in (2 s sqlite) do if /i "!DB_INPUT!"=="%%V" set "DB_PROVIDER=sqlite"
if not defined DB_PROVIDER (
  echo   Please enter 1 ^(PostgreSQL^) or 2 ^(SQLite^).
  goto :ask_db
)

set "POSTGRES_PASSWORD="
if not "!DB_PROVIDER!"=="postgres" goto :make_dirs
if exist "!DATA_DIR!\postgres\PG_VERSION" (
  echo.
  echo ERROR: PostgreSQL data already exists at !DATA_DIR!\postgres,
  echo        but there is no .env holding its password. A new password
  echo        would not match it. Restore your previous .env, or move
  echo        that folder aside to start fresh, then re-run this script.
  pause
  exit /b 1
)
:: 48 hex characters from the OS CSPRNG. PowerShell's built-in random cmdlet is NOT used:
:: it is not cryptographically secure. Never echoed to the terminal.
for /f "usebackq delims=" %%P in (`powershell -NoProfile -NonInteractive -Command "$b = New-Object byte[] 24; [Security.Cryptography.RNGCryptoServiceProvider]::new().GetBytes($b); -join ($b | ForEach-Object { $_.ToString('x2') })" 2^>nul`) do set "POSTGRES_PASSWORD=%%P"
if not defined POSTGRES_PASSWORD goto :password_failed
if "!POSTGRES_PASSWORD:~47,1!"=="" goto :password_failed
if not "!POSTGRES_PASSWORD:~48!"=="" goto :password_failed
for /f "delims=0123456789abcdef" %%X in ("!POSTGRES_PASSWORD!") do goto :password_failed

:: ── Create directories ────────────────────────────────────────
:make_dirs
echo.
echo Creating data directories...
if not exist "!DATA_DIR!\db" mkdir "!DATA_DIR!\db"
if not exist "!DATA_DIR!\uploads" mkdir "!DATA_DIR!\uploads"
if "!DB_PROVIDER!"=="postgres" if not exist "!DATA_DIR!\postgres" mkdir "!DATA_DIR!\postgres"
call :is_dir "!DATA_DIR!\db"
if not defined IS_DIR goto :mkdir_failed
call :is_dir "!DATA_DIR!\uploads"
if not defined IS_DIR goto :mkdir_failed
if not "!DB_PROVIDER!"=="postgres" goto :write_env
call :is_dir "!DATA_DIR!\postgres"
if not defined IS_DIR goto :mkdir_failed

:: ── Write .env ────────────────────────────────────────────────
:: .env holds the database password: restrict it to this user before and
:: after writing it. Mirrors install.sh:
::   PostgreSQL: COMPOSE_PROFILES=postgres turns on the db service in the
::   single docker-compose.yml. The password is hex, so it goes into the
::   URL as-is.
::   SQLite: no profile and no database keys, so the compose defaults apply.
:: The keys are BLACKVAULT_* so a DATABASE_URL set in the user's environment
:: can never override them (see docker-compose.yml).
:write_env
type nul > ".env"
call :restrict_env
if "!DB_PROVIDER!"=="postgres" goto :write_env_postgres
(
  echo # BlackVault configuration - generated by install.bat
  echo DATA_DIR=!DATA_DIR!
  echo PORT=!PORT!
  echo BLACKVAULT_DB_PROVIDER=sqlite
  echo BLACKVAULT_PUBLIC_URL=!PUBLIC_URL!
  echo BLACKVAULT_TRUSTED_PROXIES=!TRUSTED_PROXIES!
  echo BLACKVAULT_DIRECT_ACCESS_INITIAL=!DIRECT_ACCESS_INITIAL!
) > ".env"
goto :env_written
:write_env_postgres
(
  echo # BlackVault configuration - generated by install.bat
  echo DATA_DIR=!DATA_DIR!
  echo PORT=!PORT!
  echo COMPOSE_PROFILES=postgres
  echo BLACKVAULT_DB_PROVIDER=postgres
  echo BLACKVAULT_POSTGRES_PASSWORD=!POSTGRES_PASSWORD!
  echo BLACKVAULT_DATABASE_URL=postgresql://blackvault:!POSTGRES_PASSWORD!@db:5432/blackvault
  echo BLACKVAULT_PUBLIC_URL=!PUBLIC_URL!
  echo BLACKVAULT_TRUSTED_PROXIES=!TRUSTED_PROXIES!
  echo BLACKVAULT_DIRECT_ACCESS_INITIAL=!DIRECT_ACCESS_INITIAL!
) > ".env"
:env_written
:: BLACKVAULT_SOURCE absent means build: a ZIP install writes it anyway.
:: BLACKVAULT_IMAGE is added once the image has started (:record_image).
if "!SOURCE!"=="image" goto :env_write_image_mode
(echo BLACKVAULT_SOURCE=build)>>".env"
goto :env_mode_written
:env_write_image_mode
(echo BLACKVAULT_LINE=!LINE!)>>".env"
(echo BLACKVAULT_SOURCE=image)>>".env"
:env_mode_written
call :restrict_env

echo Configuration written to .env
if "!DB_PROVIDER!"=="postgres" (
  echo A random PostgreSQL password was generated and saved in .env, not shown.
  echo Keep .env safe: your database cannot be opened without it.
)
if defined ENV_ACL_FAILED (
  echo WARNING: could not restrict .env to your user account with icacls.
  echo          Other accounts on this PC may be able to read it.
)

:: ── Field-encryption key ───────────────────────────────────────
:: secrets\blackvault_encryption_key, restricted to this user; never
:: overwritten if it is already there. Mirrors install.sh.
echo.
call :ensure_encryption_key
if errorlevel 1 goto :key_failed

:: ── Get the image and start ───────────────────────────────────
:: Image mode: pull the pinned image, or, if it is not there, build it only
:: when the user says so (:pull_or_build). .env gets BLACKVAULT_IMAGE only
:: once that image has started; a failed write is reported, and the install
:: goes on to the health wait and the summary, then exits 1 at the end.
echo.
if not "!SOURCE!"=="image" goto :build_and_start
call :pull_or_build IMAGE_REF
if errorlevel 1 goto :image_stopped
echo.
echo Starting BlackVault...
set "BLACKVAULT_IMAGE=!BV_UP_IMAGE!"
%COMPOSE% up -d --no-build
if errorlevel 1 goto :compose_failed
set "BLACKVAULT_IMAGE="
call :record_image IMAGE_REF
if errorlevel 1 set "ENV_WRITE_FAILED=1"
goto :started

:build_and_start
echo Building BlackVault image (this may take a few minutes)...
%COMPOSE% build
if errorlevel 1 goto :compose_failed

echo.
echo Starting BlackVault...
%COMPOSE% up -d
if errorlevel 1 goto :compose_failed

:started
echo.
echo Waiting for health check...
:: Polled for up to two minutes, as in install.sh. A first start runs the
:: migrations (and on PostgreSQL waits for the database) and the app logs the
:: first-time setup token while it starts, so once it is healthy
:: :show_setup_token below finds the token in the log.
:: Only the status word "healthy" ends the wait: "unhealthy" and "starting"
:: keep polling, and the last status seen decides what is reported.
set "_HW=0"
set "_HF=0"
:health_wait
call :health_status
if "!HEALTH!"=="healthy" goto :health_ok
:: Seen restarting, exited or missing three times: the app refuses to start
:: by exiting, and Docker starts it over and over. That is a failed start,
:: not a slow one, and the wait ends.
if "!HEALTH!"=="restarting" set /a _HF+=1
if "!HEALTH!"=="exited" set /a _HF+=1
if "!HEALTH!"=="missing" set /a _HF+=1
if !_HF! GEQ 3 goto :health_timed_out
set /a _HW+=1
if !_HW! GEQ 60 goto :health_timed_out
timeout /t 2 /nobreak >nul
goto :health_wait
:health_timed_out
if "!HEALTH!"=="unhealthy" echo WARNING: the BlackVault container is unhealthy. Check the logs with:
if "!HEALTH!"=="restarting" echo WARNING: the BlackVault container keeps restarting: the app stops during startup, and says why in its log. Check the logs with:
if "!HEALTH!"=="exited" echo WARNING: the BlackVault container has exited: the app stopped during startup, and says why in its log. Check the logs with:
if "!HEALTH!"=="missing" echo WARNING: no running BlackVault container was found. Check the logs with:
if not defined HEALTH echo WARNING: BlackVault did not become healthy within two minutes. Check the logs with:
echo   %COMPOSE% logs blackvault
goto :health_done
:health_ok
echo BlackVault is running.
:health_done

:: ── Summary ───────────────────────────────────────────────────
echo.
echo ╔══════════════════════════════════════════════════════════╗
if "!HEALTH!"=="healthy" echo ║  BlackVault is ready^^!                                    ║
if not "!HEALTH!"=="healthy" echo ║  BlackVault was started, but is NOT healthy.             ║
echo ╚══════════════════════════════════════════════════════════╝
echo.
echo   URL:         !PUBLIC_URL!
echo   Data stored: !DATA_DIR!
echo   Database:    !DB_PROVIDER!
if "!DIRECT_ACCESS_INITIAL!"=="on" echo   Direct:      http://^<this machine's IP^>:!PORT! (direct access on)
echo.
echo   To stop BlackVault:    %COMPOSE% down
echo   To update BlackVault:  update.bat
echo.
:: A .env that could not be written after the start (see above) fails the
:: install too; said here, before the pause, so it is on the screen.
if defined ENV_WRITE_FAILED echo ERROR: BlackVault was started, but .env could not be written (see above).
:: ── First-time setup token (only while no admin account exists) ──
call :show_setup_token PUBLIC_URL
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

:summary_existing
set "SUMMARY_PORT=3000"
if defined ENV_PORT set "SUMMARY_PORT=!ENV_PORT!"
echo.
echo ╔══════════════════════════════════════╗
echo ║   BlackVault is running.             ║
echo ╚══════════════════════════════════════╝
echo.
echo   URL: http://localhost:!SUMMARY_PORT!
echo.
pause
exit /b 0

:env_unreadable
echo ERROR: .env holds a line this script does not read: see the Note above.
echo        Correct that line and run this script again. BlackVault was not
echo        started and no setting was changed.
pause
exit /b 1

:public_url_missing
echo.
echo No input received; BLACKVAULT_PUBLIC_URL is required. Aborting.
pause
exit /b 1

:line_unknown
echo ERROR: unknown line "!LINE!": use latest or develop. Nothing was changed.
pause
exit /b 1

:line_dirty
echo ERROR: this checkout has local changes, so it cannot switch to !LINE_BRANCH!.
echo        See them with: git status
echo        Nothing was changed.
pause
exit /b 1

:line_no_image
echo ERROR: could not work out the image for this commit. Nothing was changed.
pause
exit /b 1

:existing_no_image
echo ERROR: .env has BLACKVAULT_SOURCE=image but no BLACKVAULT_IMAGE, there is no local
echo        build to start, and the image for this checkout could not be worked out.
echo        Nothing was changed.
pause
exit /b 1

:: :pull_or_build stopped (it said why), or a write after the start failed
:: (:record_image said what .env should hold).
:image_stopped
pause
exit /b 1

:data_dir_refused
echo ERROR: no usable data directory was given. Nothing was changed.
pause
exit /b 1

:password_failed
set "POSTGRES_PASSWORD="
echo ERROR: could not generate a database password.
echo        Windows PowerShell is required to generate it securely.
pause
exit /b 1

:mkdir_failed
echo ERROR: could not create the data directories under: !DATA_DIR!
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
echo        Nothing was changed.
pause
exit /b 1

:compose_failed
echo.
echo ERROR: docker compose failed. See the output above.
pause
exit /b 1

:key_failed
echo        BlackVault was not started.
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

:: :check_data_dir - sets DATA_DIR_OK when a line DATA_DIR=[the value of
:: DATA_DIR], as :write_env writes it, is read back by :env_value as exactly
:: that value. The line is written to a scratch .env in a folder of its own
:: under TEMP and read there, so every rule of the reader applies and none
:: is repeated here.
:check_data_dir
set "DATA_DIR_OK="
set "_CDD=%TEMP%\blackvault-install-%RANDOM%%RANDOM%"
mkdir "!_CDD!" 2>nul
if not exist "!_CDD!\" goto :eof
(echo DATA_DIR=!DATA_DIR!)>"!_CDD!\.env"
pushd "!_CDD!"
call :env_value DATA_DIR >nul
popd
rd /s /q "!_CDD!" >nul 2>&1
if defined _EV_BAD goto :eof
if "!_EV!"=="!DATA_DIR!" set "DATA_DIR_OK=1"
goto :eof

:: Sets ENV_DATA_DIR and ENV_PORT from .env, as :env_value reads them, and
:: ENV_UNREADABLE when either line is one it refuses.
:read_env
set "ENV_UNREADABLE="
call :env_value DATA_DIR
set "ENV_DATA_DIR=!_EV!"
if defined _EV_BAD set "ENV_UNREADABLE=1"
call :env_value PORT
set "ENV_PORT=!_EV!"
if defined _EV_BAD set "ENV_UNREADABLE=1"
goto :eof

:: Sets IS_DIR=1 when %1 is an existing directory, else clears it.
:is_dir
set "IS_DIR="
set "_ATTR="
for %%I in ("%~1") do set "_ATTR=%%~aI"
if defined _ATTR if /i "!_ATTR:~0,1!"=="d" set "IS_DIR=1"
goto :eof

:: Restricts .env to the current user: grant the user full control first,
:: and only then drop inherited permissions, so a failure never leaves the
:: file unreadable. Sets ENV_ACL_FAILED on failure.
:restrict_env
set "_SID="
for /f "tokens=2 delims=," %%S in ('whoami /user /fo csv /nh 2^>nul') do set "_SID=%%~S"
if not defined _SID (
  set "ENV_ACL_FAILED=1"
  goto :eof
)
icacls ".env" /grant:r "*!_SID!:F" >nul 2>&1
if errorlevel 1 (
  set "ENV_ACL_FAILED=1"
  goto :eof
)
icacls ".env" /inheritance:r >nul 2>&1
if errorlevel 1 set "ENV_ACL_FAILED=1"
goto :eof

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

:: :install_line_prompt - asks which line a new install follows and sets LINE
:: to latest or develop. Mirrors install_line_prompt in install.sh: Enter, or
:: the end of input (which set /p cannot tell from Enter), takes latest, so
:: this never loops at the end of input.
:install_line_prompt
echo.
echo Which line should BlackVault follow?
echo   latest  - tested releases (recommended)
echo   develop - every change, as soon as it is merged
:install_line_again
set "LINE_INPUT="
set /p "LINE_INPUT=Line [latest]: "
if defined LINE_INPUT set "LINE_INPUT=!LINE_INPUT:"=!"
if defined LINE_INPUT set "LINE_INPUT=!LINE_INPUT: =!"
if defined LINE_INPUT set "LINE_INPUT=!LINE_INPUT:	=!"
set "LINE="
if not defined LINE_INPUT set "LINE=latest"
if /i "!LINE_INPUT!"=="latest" set "LINE=latest"
if /i "!LINE_INPUT!"=="develop" set "LINE=develop"
if defined LINE goto :eof
echo   Please answer latest or develop.
goto :install_line_again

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
