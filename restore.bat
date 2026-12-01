@echo off
:: restore.bat - rebuild this BlackVault install from a full backup.
:: Windows twin of restore.sh (full-backups spec, section 3): change them
:: together. :env_value and :require_compose (bottom) are the same
:: subroutines as in backup.bat, and :run_with_passphrase holds backup.bat's
:: PowerShell step, character for character: change them together too
:: (scripts/full-restore-wrapper.test.ts compares them).
::
::   restore.bat <file> [--passphrase-file <path>] [--yes]
::
:: <file> is a full backup made by backup.bat or the Settings button
:: (blackvault-full-<time>.bvb): a file name in the backup folder
:: (BLACKVAULT_BACKUP_DIR in .env, by default <DATA_DIR>\backups), or a path
:: to a file in that folder. Copy the backup there first.
::
:: IT REPLACES EVERYTHING the backup holds: every record in the database and
:: every uploaded photo and document. User accounts, settings and the audit
:: log are kept. The backup may come from another machine with a different
:: encryption key.
::
:: WHAT IT DOES, in this order:
::   1. Checks the backup in a one-off container. A wrong passphrase or a
::      damaged file stops here: nothing was changed, BlackVault not stopped.
::   2. Asks you to type RESTORE (skipped with --yes).
::   3. Stops BlackVault and takes a snapshot of the database and the uploads
::      folder into backups\ (scripts\db-snapshot.bat). If that fails it
::      starts BlackVault again and stops: nothing was changed.
::      Before the stop, a running BlackVault is asked whether a full backup
::      is in progress. If one is, the script stops here instead: nothing was
::      changed and BlackVault keeps running. Run it again afterwards.
::   4. Restores, in a one-off container (see restore.sh for the steps).
::   5. Starts BlackVault.
:: IF STEP 4 FAILS, for any reason, the install is put back, BlackVault is
:: started again, and this script exits 1. The uploads are always put back.
:: The DATABASE is put back from the snapshot only if the restore had reached
:: its database step: the restore program leaves a marker folder,
:: <uploads>\.restore-<time>.db-started, just before that step. No marker
:: means the database was never touched, and it is left alone. If the
:: rollback itself fails, BlackVault is NOT started.
::
:: THE MARKER AND STARTING. BlackVault refuses to start while a marker is in
:: the uploads folder. So this script removes its own marker before it starts
:: BlackVault, after a restore that finished and after a rollback that worked;
:: when the marker cannot be removed it does not start BlackVault, exits 1 and
:: prints the command that removes it. A marker left by an EARLIER restore
:: (one with no recovery file) stops this script before anything is checked.
::
:: THE RECOVERY FILE. Before step 4 this script prints, and writes to
:: backups\restore-<time>-RECOVERY.txt (and flushes to the disk), where the
:: snapshot is and the commands that put it back by hand. A batch file cannot catch Ctrl-C or a closed
:: window: if this script is interrupted, that file is all there is to say
:: the install may be half restored. It is deleted when the restore succeeds
:: or the automatic rollback has worked; while one exists, this script
:: refuses to start.
:: The rollback's file work is scripts/snapshot-restore.sh, run as root in a
:: one-off container with backups\ mounted read-only - the same script
:: restore.sh uses. PostgreSQL is put back with psql in the db container:
:: the dump is loaded into a NEW database, and only then swapped in.
::
:: THE PASSPHRASE NEVER TOUCHES cmd.exe, exactly as in backup.bat, and it is
:: asked for ONCE. The backup is opened twice (the check, then
:: the restore) and cmd.exe must not hold the passphrase in between. So ONE
:: PowerShell process (:run_with_passphrase) reads --passphrase-file, or
:: asks without echo, and then does three things itself, stopping at the
:: first that fails:
::   a. starts docker for the check (step 1), the passphrase on its standard
::      input, its standard output sent to standard error;
::   b. runs steps 2 and 3 by starting THIS SCRIPT again in a child cmd.exe
::      (BV_RESTORE_PHASE is set: see :prepare_phase). The child inherits
::      PowerShell's environment, which never holds the passphrase;
::   c. starts docker for the restore (step 4), the passphrase on its
::      standard input.
:: The passphrase exists only in that PowerShell process's memory and in the
:: two pipes: in no environment, on no command line, in no file.
:: What the child found out (where the snapshot is) comes back in a small
:: file in the TEMP folder (BV_HANDOFF): two paths, no secret. The same file says how
:: far things got: no file = the check did not pass; a file without its
:: `ready` line = step 2 or 3 stopped, and said why; `ready` = the restore
:: program was started, and the exit code is the restore program's. The
:: child checks that its `ready` line really is in the file before it lets
:: the restore start.
:: With no --passphrase-file and no console this script stops at once.
::
:: --yes: without a console there is nobody to type RESTORE, so --yes is
:: required; without it the script stops before anything is checked.
::
:: The two programs run as
::   docker compose run --rm -T blackvault node dist/scripts/full-backup.mjs --verify <name>
::   docker compose run --rm -T blackvault node dist/scripts/full-restore.mjs --stamp <time> <name>
:: with no --user and no --no-deps, for the reasons given in backup.bat.
::
:: It never pauses. EXIT CODE: 0 restored, 1 failed (rolled back, or nothing
:: was changed). A failure ends with one ERROR line that says which.

:: Started again by :run_with_passphrase for steps 2 and 3 (see THE
:: PASSPHRASE NEVER TOUCHES cmd.exe above).
if defined BV_RESTORE_PHASE goto :prepare_phase

:: Arguments are read BEFORE changing folder: a relative path is relative to
:: where the user ran this from. `shift /1`, never a bare `shift`: a bare
:: shift also replaces argument 0, the path of this script, and the script's
:: own folder and path, read from it further down, would then be the last
:: argument's (the passphrase file's).
setlocal DisableDelayedExpansion
set "BV_PASSFILE="
set "BV_YES="
set "BV_FILE_GIVEN="
set "BV_FILE_NAME="
set "BV_FILE_DIR="
set "BV_FILE_IS_PATH="
set "BV_FILE_SHOWN="

:parse_args
if "%~1"=="" goto :args_done
if /i "%~1"=="--passphrase-file" goto :arg_passfile
if /i "%~1"=="--yes" goto :arg_yes
set "BV_ARG=%~1"
if "%BV_ARG:~0,1%"=="-" goto :arg_unknown
if defined BV_FILE_GIVEN goto :arg_unknown
set "BV_FILE_GIVEN=1"
set "BV_FILE_SHOWN=%~1"
set "BV_FILE_NAME=%~nx1"
set "BV_FILE_DIR=%~dp1"
if not "%~1"=="%~nx1" set "BV_FILE_IS_PATH=1"
shift /1
goto :parse_args

:arg_unknown
:: Never echoed back: it could be a passphrase typed here by mistake.
>&2 echo ERROR: unknown argument. Usage: restore.bat file [--passphrase-file path] [--yes]
exit /b 1

:arg_passfile
if "%~2"=="" goto :arg_missing
set "BV_PASSFILE=%~f2"
shift /1
shift /1
goto :parse_args

:arg_yes
set "BV_YES=1"
shift /1
goto :parse_args

:arg_missing
>&2 echo ERROR: %~1 needs a value. Usage: restore.bat file [--passphrase-file path] [--yes]
exit /b 1

:args_done
set "BV_ARG="
if defined BV_FILE_GIVEN goto :file_given
>&2 echo ERROR: no backup file was given. Usage: restore.bat file [--passphrase-file path] [--yes]
exit /b 1
:file_given
:: This script's own full path, read BEFORE the folder changes. When the
:: script was started by a quoted relative name (bv\restore.bat, in quotes,
:: from the folder above), cmd.exe works out the full path of argument 0 again
:: from the CURRENT folder each time it is read: read after the `cd /d` below
:: it would name bv\bv\restore.bat, and steps 5 to 7 could not be started.
set "BV_SELF=%~f0"
:: Run from the folder this script lives in (.env and docker-compose.yml).
cd /d "%~dp0"
setlocal EnableDelayedExpansion

:: -- 1. The passphrase source, and the confirmation -----------------
set "BV_CONSOLE=1"
powershell -NoProfile -NonInteractive -Command "if ([Console]::IsInputRedirected) { exit 1 } else { exit 0 }" >nul 2>&1
if errorlevel 1 set "BV_CONSOLE="
if not defined BV_PASSFILE goto :need_console
if not exist "!BV_PASSFILE!" goto :passfile_unreadable
if exist "!BV_PASSFILE!\" goto :passfile_unreadable
for %%F in ("!BV_PASSFILE!") do if %%~zF EQU 0 goto :passfile_empty
goto :passphrase_source_ok
:passfile_unreadable
>&2 echo ERROR: cannot read the passphrase file !BV_PASSFILE!.
exit /b 1
:passfile_empty
>&2 echo ERROR: the passphrase file !BV_PASSFILE! is empty.
exit /b 1
:need_console
if defined BV_CONSOLE goto :passphrase_source_ok
>&2 echo ERROR: no passphrase: standard input is not a console, so there is nobody to ask. Use --passphrase-file path. Nothing was done.
exit /b 1
:passphrase_source_ok
:: A restore replaces all data. Nobody at a console to confirm:
:: --yes, or stop now.
if defined BV_YES goto :confirm_source_ok
if defined BV_CONSOLE goto :confirm_source_ok
>&2 echo ERROR: a restore replaces all data and must be confirmed, but standard input is not a console. Add --yes to confirm. Nothing was done.
exit /b 1
:confirm_source_ok

:: -- 2. The install ------------------------------------------------
if not exist "scripts\db-snapshot.bat" goto :incomplete
if not exist "scripts\snapshot-restore.sh" goto :incomplete
goto :complete
:incomplete
>&2 echo ERROR: scripts\db-snapshot.bat or scripts\snapshot-restore.sh is missing; run restore.bat from a complete BlackVault folder. Nothing was changed.
exit /b 1
:complete
call :require_compose
if defined COMPOSE goto :compose_ok
if not defined _CV set "_CV=none"
>&2 echo ERROR: BlackVault needs Docker Compose v2.20 or newer, run as 'docker compose' (found: !_CV!). Nothing was done.
exit /b 1
:compose_ok

:: docker compose must read the BLACKVAULT_* keys from .env only, never from
:: this console, and the one-off containers must not inherit an
:: uploads-snapshot marker (see rotate-key.bat).
set "BLACKVAULT_DATABASE_URL="
set "BLACKVAULT_DB_PROVIDER="
set "BLACKVAULT_POSTGRES_PASSWORD="
set "BLACKVAULT_UPLOADS_SNAPSHOT="
set "BLACKVAULT_BACKUP_DIR="
:: Used by the shared PowerShell step: ask once per call, no time limit.
set "BV_MODE=verify"
set "BV_LIMIT="

:: docker compose takes DATA_DIR from this console before .env; this script
:: and scripts\db-snapshot.bat read .env. If the two differ, the snapshot
:: would be of one install and the restore of another.
call :env_value DATA_DIR
if defined _EV_BAD goto :env_unreadable
set "BV_HOST_DATA=!_EV!"
if not defined DATA_DIR goto :data_dir_ok
if "!DATA_DIR!"=="!BV_HOST_DATA!" goto :data_dir_ok
>&2 echo ERROR: DATA_DIR is set in this console and is not the DATA_DIR in .env, so docker compose and the snapshot would use different folders. Make them agree: put the folder in .env as DATA_DIR=[absolute path] (preferred, and the fix when .env has no DATA_DIR line), or run 'set DATA_DIR=' if .env is right. Nothing was done.
exit /b 1
:data_dir_ok
if not defined BV_HOST_DATA set "BV_HOST_DATA=.\data"
:: .env may spell DATA_DIR with forward slashes (./data), which docker compose
:: accepts. The folder is looked into below with `if exist` and `for`, whose
:: wildcards need backslashes, so the host-side copy of the path gets them.
set "BV_HOST_DATA=!BV_HOST_DATA:/=\!"
:: An earlier restore that did not end cleanly left its recovery
:: file. Never start a second restore on top of a possibly half-restored install.
if not exist "backups\restore-*-RECOVERY.txt" goto :no_recovery_pending
>&2 echo ERROR: an earlier restore did not finish cleanly: a restore-[time]-RECOVERY.txt file is still in !CD!\backups. Read it: it says how to put the install back as it was. If BlackVault is running and you have checked it, delete that file instead; or, if you mean to replace this install with a backup anyway, delete that file. Then run the restore again. Nothing was done.
exit /b 1
:no_recovery_pending
:: BlackVault refuses to start while any restore marker is in the uploads
:: folder, whichever restore left it. With a recovery file the check above
:: has already stopped this run; a marker WITHOUT one was left by a restore
:: nobody can put back from here any more. It is never removed silently, and
:: a restore is never run on top of it: BlackVault could not be started
:: afterwards, neither after a success nor after a rollback. Every marker is
:: named, with ONE command line that removes them all.
::
:: WHAT COUNTS AS A MARKER, everywhere in this script: anything directly
:: under the uploads folder named .restore-[stamp].db-started, a folder (what
:: the restore program creates) or a file, whatever [stamp] is; the same rule
:: as scripts\snapshot-restore.sh and the app's own start. (A dangling link,
:: which they count too, cannot be seen by `if exist`; inside the container
:: it still is one, and the app refuses on it.)
::
:: Looked for from the host when the uploads folder is there. When it is not
:: (it is mounted from somewhere other than [DATA_DIR]\uploads), a container
:: is asked. If that fails too, the restore does not start: "could not check"
:: is never taken for "no marker". The command prints one stamp per line and
:: then, only if it worked, the line BV-MARKERS-ASKED.
set "BV_OLD_COUNT=0"
set "BV_OLD_MARKERS="
set "BV_OLD_CMDS="
set "BV_OLD_WHERE=!BV_HOST_DATA!\uploads\"
if not exist "!BV_HOST_DATA!\uploads\" goto :old_markers_ask
for /d %%M in ("!BV_HOST_DATA!\uploads\.restore-*.db-started") do (set "BV_ONE=%%~nxM"& call :old_marker_named)
for %%M in ("!BV_HOST_DATA!\uploads\.restore-*.db-started") do (set "BV_ONE=%%~nxM"& call :old_marker_named)
goto :old_markers_known
:old_markers_ask
set "BV_OLD_WHERE=/app/uploads/"
set "BV_MARKERS_ASKED="
:: What Docker writes to standard error is kept, and shown only when the
:: question failed. A stamp is one whole line: eol=/ because a file name can
:: never start with / (the default, ;, would drop a line that starts with it),
:: and it reaches the subroutine in a variable, never as a `call` argument.
set "BV_MARKERS_ERR=%TEMP%\blackvault-restore-markers-%RANDOM%%RANDOM%.log"
for /f "usebackq eol=/ delims=" %%S in (`%COMPOSE% run --rm -T --no-deps --user 0:0 --entrypoint /bin/sh -v "!CD!\backups:/bv-backups:ro" -v "!CD!\scripts\snapshot-restore.sh:/bv-snapshot-restore.sh:ro" blackvault /bv-snapshot-restore.sh markers /app/uploads 2^>"!BV_MARKERS_ERR!" ^&^& echo BV-MARKERS-ASKED`) do (set "BV_ONE=%%S"& call :old_marker_listed)
if not defined BV_MARKERS_ASKED if exist "!BV_MARKERS_ERR!" type "!BV_MARKERS_ERR!" 1>&2
del /f /q "!BV_MARKERS_ERR!" >nul 2>&1
if defined BV_MARKERS_ASKED goto :old_markers_known
>&2 echo ERROR: could not check the uploads folder for a marker left by an earlier restore: !BV_HOST_DATA!\uploads is not there to look into, and asking inside a container failed. BlackVault refuses to start while such a marker exists, so the restore did not start. Nothing was done. Check that Docker is running (docker compose ps), then run the restore again.
exit /b 1
:old_markers_known
if "!BV_OLD_COUNT!"=="0" goto :no_old_marker
if "!BV_OLD_WHERE!"=="/app/uploads/" set "BV_OLD_MARKERS=!BV_OLD_MARKERS! (inside the container)"
>&2 echo ERROR: the uploads folder holds a marker left by an earlier restore: !BV_OLD_MARKERS!. No recovery file says how to put that restore back. BlackVault refuses to start while a marker exists, so it could not be started after this restore either. If you mean to replace what is in this install with the backup, remove every such marker first with:  !BV_OLD_CMDS!  Then run the restore again. Nothing was done.
exit /b 1
:no_old_marker

:: -- 3. The file: a name in the backup folder, or a path into it ----
:: The backup folder on the HOST: the same expression docker-compose.yml
:: mounts at /app/backups. A relative path is relative to this folder.
call :env_value BLACKVAULT_BACKUP_DIR
if defined _EV_BAD goto :env_unreadable
set "BV_HOST_DIR=!_EV!"
if defined BV_HOST_DIR goto :host_dir_known
call :env_value DATA_DIR
if defined _EV_BAD goto :env_unreadable
if not defined _EV set "_EV=.\data"
set "BV_HOST_DIR=!_EV!\backups"
:host_dir_known
if not defined BV_FILE_IS_PATH goto :file_name_check
set "BV_HOST_FULL="
for %%D in ("!BV_HOST_DIR!") do set "BV_HOST_FULL=%%~fD"
if not defined BV_HOST_FULL goto :file_outside
if not "!BV_HOST_FULL:~-1!"=="\" set "BV_HOST_FULL=!BV_HOST_FULL!\"
if /i not "!BV_FILE_DIR!"=="!BV_HOST_FULL!" goto :file_outside
:file_name_check
if not defined BV_FILE_NAME goto :file_bad_name
if "!BV_FILE_NAME:~0,1!"=="-" goto :file_bad_name
:: for /f drops a value whose first character after its leading delimiters
:: is ";" (its eol character), so a ";" anywhere is refused first.
if not "!BV_FILE_NAME:;=!"=="!BV_FILE_NAME!" goto :file_bad_name
for /f "delims=ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-" %%X in ("!BV_FILE_NAME!") do goto :file_bad_name
goto :file_mapped
:file_outside
>&2 echo ERROR: restore: !BV_FILE_SHOWN! is not in the backup folder (!BV_HOST_DIR!). Give a file name, or the path of a file in that folder.
exit /b 1
:file_bad_name
>&2 echo ERROR: restore: that is not a backup file name. Give a file name, or the path of a file in the backup folder (!BV_HOST_DIR!).
exit /b 1
:file_mapped

call :provider_from_env
if "!DB_PROVIDER!"=="unreadable" goto :env_unreadable

:: This run's time stamp. It names the recovery file, the restore container,
:: and the restore program's marker and .pre-restore folder. It is read here,
:: before the check, because the restore program's command line (below)
:: holds it and both programs are started by one PowerShell process.
set "BV_STAMP="
for /f "usebackq delims=" %%T in (`powershell -NoProfile -NonInteractive -Command "[DateTime]::UtcNow.ToString('yyyyMMdd-HHmmss')" 2^>nul`) do set "BV_STAMP=%%T"
if defined BV_STAMP goto :stamp_ok
>&2 echo ERROR: could not read the time. Nothing was changed; BlackVault was not stopped.
exit /b 1
:stamp_ok
set "BV_RECOVERY=backups\restore-!BV_STAMP!-RECOVERY.txt"
:: The one-off restore container gets a name, so that it can be stopped by name.
set "BV_CONTAINER=blackvault-restore-!BV_STAMP!"
:: docker-compose.yml mounts <DATA_DIR>\uploads at /app/uploads. The restore
:: program's marker and its .pre-restore folder are looked for here.
set "BV_HOST_UPLOADS=!BV_HOST_DATA!\uploads"
set "BV_MARKER=!BV_HOST_UPLOADS!\.restore-!BV_STAMP!.db-started"

:: -- 4. Check the backup; then steps 5 to 7; then restore ------------
:: One call, one passphrase prompt. :run_with_passphrase runs
:: the check; if it passes, :prepare_phase (steps 5 to 7: confirm, stop,
:: snapshot, recovery file) in a child cmd.exe; if that exits 0, the restore.
>&2 echo Checking the backup !BV_FILE_NAME! (nothing is changed yet)...
set "BV_DOCKER_ARGS=compose run --rm -T blackvault node dist/scripts/full-backup.mjs --verify !BV_FILE_NAME!"
set "BV_DOCKER_ARGS_2=compose run --rm -T --name !BV_CONTAINER! blackvault node dist/scripts/full-restore.mjs --stamp !BV_STAMP! !BV_FILE_NAME!"
set "BV_BETWEEN=!BV_SELF!"
set "BV_HANDOFF=%TEMP%\blackvault-restore-handoff-%RANDOM%%RANDOM%.txt"
del /f /q "!BV_HANDOFF!" >nul 2>&1
set "BV_RESTORE_PHASE=prepare"
call :run_with_passphrase
set "BV_RESTORE_PHASE="
goto :programs_returned

:: ====================================================================
:: :prepare_phase - steps 5 to 7, run in a CHILD cmd.exe that the PowerShell
:: step starts between the check and the restore. Everything set above
:: (BV_*, COMPOSE, DB_PROVIDER) is inherited through the environment; the
:: passphrase is not in it. Exit 0 = go on and restore. Any other exit =
:: stop: this phase has printed why, and has started BlackVault again if it
:: had stopped it. The first line it writes to BV_HANDOFF says it was
:: reached (the check passed); the last ones hand back the snapshot paths.
:: ====================================================================
:prepare_phase
setlocal EnableDelayedExpansion
set "BV_RESTORE_PHASE="
if not defined BV_HANDOFF goto :prepare_misuse
if not defined BV_STAMP goto :prepare_misuse
cd /d "%~dp0"
>"!BV_HANDOFF!" echo phase=prepare
if exist "!BV_HANDOFF!" goto :prepare_started
>&2 echo ERROR: could not write !BV_HANDOFF!. Nothing was changed; BlackVault was not stopped.
exit /b 1
:prepare_misuse
>&2 echo ERROR: BV_RESTORE_PHASE is set in this console; it is for this script's own use. Run 'set BV_RESTORE_PHASE=' and start the restore again. Nothing was done.
exit /b 1
:prepare_started

:: -- 5. Confirm ------------------------------------------------------
if defined BV_YES goto :confirmed
>&2 echo.
>&2 echo This will REPLACE what is in this BlackVault install with the backup !BV_FILE_NAME!:
>&2 echo   - every record in the database (firearms, accessories, ammunition, gear,
>&2 echo     documents, range sessions, kits, ...)
>&2 echo   - every uploaded photo and document
>&2 echo User accounts, settings and the audit log are kept. The photos and documents
>&2 echo that are here now are kept in the uploads folder, under .pre-restore-[time]\.
>&2 echo BlackVault is stopped while this runs.
set "BV_CONFIRM="
set /p "BV_CONFIRM=Type RESTORE to continue: "
if "!BV_CONFIRM!"=="RESTORE" goto :confirmed
>&2 echo ERROR: not confirmed. Nothing was changed; BlackVault was not stopped.
exit /b 1
:confirmed

:: This run's two names must be free. If one exists (a second run in the
:: same second, a clock set back), the restore program would refuse - and a
:: leftover .pre-restore folder would then read as "the restore finished".
if exist "!BV_HOST_UPLOADS!\.pre-restore-!BV_STAMP!" goto :stamp_taken
if exist "!BV_MARKER!" goto :stamp_taken
goto :stamp_free
:stamp_taken
>&2 echo ERROR: a .pre-restore-!BV_STAMP! or .restore-!BV_STAMP!.db-started folder already exists in !BV_HOST_UPLOADS! (left by an earlier restore with the same time stamp). Wait a second and run the restore again. Nothing was changed; BlackVault was not stopped.
exit /b 1
:stamp_free

:: A full backup that is running right now (the Settings button, backup.bat,
:: a scheduled task) would be ended by the stop below, and the restore
:: program, which takes the same lock, would say "already running" only
:: after the snapshot. So the running app container is asked first, and the
:: rule for "is that lock live" stays the engine's own (full-backup.mjs
:: --lock-status: exit 0 free; exit 2 held, with a line naming the holder).
:: Any other answer means the question failed, not that a backup runs (an
:: image from before --lock-status answers 1), and never blocks a restore.
:: With BlackVault stopped there is no container to ask and nothing the stop
:: could end; the restore program's own lock still applies. As restore.sh.
set "BV_RUNNING="
for /f "usebackq delims=" %%I in (`%COMPOSE% ps --status running -q blackvault 2^>nul`) do set "BV_RUNNING=1"
if not defined BV_RUNNING goto :lock_checked
:: The answer goes to a file: a free lock (exit 0) is not worth a line on the
:: screen, and anything else is shown. Held takes both the exit code 2 and a
:: line that says state=held: an exit 2 from anything else (docker itself) is
:: not a running backup. The line ends with what the holder does (purpose=),
:: as its lock says: BV_LOCK_HELD becomes restore or backup. A restore that
:: was stopped leaves its lock behind, live until its heartbeat is 5 minutes
:: old. A lock written by an image from before the lock named it says
:: neither (BV_LOCK_HELD stays 1). As restore.sh.
set "BV_LOCK_LOG=%TEMP%\blackvault-restore-lock-%RANDOM%%RANDOM%.log"
%COMPOSE% exec -T -u 1001:1001 blackvault node dist/scripts/full-backup.mjs --lock-status >"!BV_LOCK_LOG!" 2>&1 <nul
set "BV_LOCK_RC=!errorlevel!"
set "BV_LOCK_HELD="
if not "!BV_LOCK_RC!"=="0" if exist "!BV_LOCK_LOG!" type "!BV_LOCK_LOG!" 1>&2
if "!BV_LOCK_RC!"=="2" findstr /c:"state=held" "!BV_LOCK_LOG!" >nul 2>&1 && set "BV_LOCK_HELD=1"
if defined BV_LOCK_HELD findstr /c:" purpose=restore" "!BV_LOCK_LOG!" >nul 2>&1 && set "BV_LOCK_HELD=restore"
if "!BV_LOCK_HELD!"=="1" findstr /c:" purpose=backup" "!BV_LOCK_LOG!" >nul 2>&1 && set "BV_LOCK_HELD=backup"
del /f /q "!BV_LOCK_LOG!" >nul 2>&1
if "!BV_LOCK_RC!"=="0" goto :lock_checked
if defined BV_LOCK_HELD goto :lock_held
>&2 echo WARNING: could not check whether a full backup is running (exit !BV_LOCK_RC!; an image from before this check answers like that). If one is running, stopping BlackVault ends it. Going on with the restore.
goto :lock_checked
:lock_held
if "!BV_LOCK_HELD!"=="restore" goto :lock_held_restore
if "!BV_LOCK_HELD!"=="backup" goto :lock_held_backup
>&2 echo ERROR: a full backup or restore is running (the line above names it), so the restore did not start. Nothing was changed; BlackVault was not stopped. Run the restore again when it has finished.
exit /b 1
:lock_held_restore
>&2 echo ERROR: a full restore is running, or one was stopped less than 5 minutes ago (the line above names it), so this restore did not start. Nothing was changed; BlackVault was not stopped. Run it again when that restore has finished, or 5 minutes after it was stopped.
exit /b 1
:lock_held_backup
>&2 echo ERROR: a full backup is running (the line above names it), so the restore did not start. Nothing was changed; BlackVault was not stopped. Run the restore again when the backup has finished.
exit /b 1
:lock_checked

:: -- 6. Stop the app, snapshot the database and the uploads ---------
>&2 echo Stopping BlackVault...
%COMPOSE% stop blackvault 1>&2
if not errorlevel 1 goto :stopped
>&2 echo ERROR: could not stop BlackVault. Nothing was changed.
exit /b 1
:stopped

>&2 echo Taking a snapshot of the database and the uploads folder...
set "BV_SNAP_LOG=%TEMP%\blackvault-restore-snapshot-%RANDOM%%RANDOM%.log"
call scripts\db-snapshot.bat > "!BV_SNAP_LOG!" 2>&1
set "BV_SNAP_RC=!errorlevel!"
type "!BV_SNAP_LOG!" 1>&2
:: "Database snapshot saved: <path>" is db-snapshot.bat's contract.
set "BV_DB_SNAPSHOT="
for /f "usebackq tokens=1,* delims=:" %%A in (`findstr /b /c:"Database snapshot saved:" "!BV_SNAP_LOG!"`) do set "BV_DB_SNAPSHOT=%%B"
del /f /q "!BV_SNAP_LOG!" >nul 2>&1
if defined BV_DB_SNAPSHOT for /f "tokens=* delims= " %%V in ("!BV_DB_SNAPSHOT!") do set "BV_DB_SNAPSHOT=%%V"
set "BV_UPLOADS_SNAPSHOT="
if exist "backups\.uploads-snapshot-marker" set /p BV_UPLOADS_SNAPSHOT=<"backups\.uploads-snapshot-marker"
:: The marker is for update.bat's next `up`; a restore leaves no plaintext for the app to snapshot.
del /f /q "backups\.uploads-snapshot-marker" >nul 2>&1
if "!BV_SNAP_RC!"=="0" goto :snapshot_taken
call :start_app_or_warn
>&2 echo ERROR: the snapshot before the restore failed (see above), so the restore did not start. Nothing was changed.
exit /b 1
:snapshot_taken
if not defined BV_DB_SNAPSHOT goto :no_database
if not exist "!BV_DB_SNAPSHOT!" goto :no_database
goto :have_snapshot
:no_database
call :start_app_or_warn
>&2 echo ERROR: there is no database to snapshot yet, so a failed restore could not be undone. Start BlackVault once (docker compose up -d), wait until it is up, then run the restore again. Nothing was changed.
exit /b 1
:have_snapshot
call :snapshot_names

:: -- 7. The recovery file, then the restore --------------------------
call :write_recovery
if exist "!BV_RECOVERY!" goto :recovery_written
call :start_app_or_warn
>&2 echo ERROR: could not write the recovery file !BV_RECOVERY!, so the restore did not start. Nothing was changed.
exit /b 1
:recovery_written
:: The recovery file has to survive a power cut during the restore: it is all
:: that says the install may be half restored. cmd.exe cannot flush a file,
:: so PowerShell opens it and flushes it to the disk (FileStream.Flush with
:: flushToDisk, which is FlushFileBuffers), as restore.sh runs `sync`. A
:: flush that fails is one WARNING: the file was written, only its
:: durability is in doubt.
set "BV_FLUSH_FILE=!CD!\!BV_RECOVERY!"
powershell -NoProfile -NonInteractive -Command "try { $f = [IO.File]::Open($env:BV_FLUSH_FILE, 'Open', 'ReadWrite', 'ReadWrite'); try { $f.Flush($true) } finally { $f.Close() }; exit 0 } catch { exit 1 }" >nul 2>&1
if errorlevel 1 >&2 echo WARNING: the recovery file !BV_RECOVERY! could not be flushed to the disk, so it may not be there yet. After a power cut during the restore it could be missing: the snapshot it names would still be in backups.
set "BV_FLUSH_FILE="
>&2 echo.
>&2 echo If this script is interrupted from here on, the install may be half restored.
>&2 echo How to put it back is in !CD!\!BV_RECOVERY!:
>&2 echo ----------------------------------------------------------------------
type "!BV_RECOVERY!" 1>&2
>&2 echo ----------------------------------------------------------------------
>&2 echo.

:: Hand the snapshot paths back, and say "ready": from here on the restore
:: program counts as started.
>>"!BV_HANDOFF!" echo db=!BV_DB_SNAPSHOT!
>>"!BV_HANDOFF!" echo uploads=!BV_UPLOADS_SNAPSHOT!
>>"!BV_HANDOFF!" echo ready=1
:: The script the user started reads `ready` as "the restore program ran". An
:: append that failed (a full TEMP disk, a file that can no longer be
:: written) does not stop a batch file by itself, and exiting 0 without the
:: line would run the restore and then throw its result away: no start, no
:: rollback, no message. So the line is looked for in the file, and without
:: it this phase stops here. Nothing was changed yet: the recovery file is
:: removed again and BlackVault is started.
findstr /x /c:"ready=1" "!BV_HANDOFF!" >nul 2>&1
if errorlevel 1 goto :handoff_failed
:: The snapshot's path is what a rollback is made from: its line must be
:: there too, and not empty.
findstr /b /r /c:"db=." "!BV_HANDOFF!" >nul 2>&1
if errorlevel 1 goto :handoff_failed
>&2 echo Restoring !BV_FILE_NAME!. A large backup can take a while...
exit /b 0
:handoff_failed
del /f /q "!BV_RECOVERY!" >nul 2>&1
if exist "!BV_RECOVERY!" >&2 echo WARNING: could not delete !BV_RECOVERY!; delete it by hand, or the next restore will refuse to start.
call :start_app_or_warn
>&2 echo ERROR: could not write to !BV_HANDOFF! (its ready line or its db line is missing), so the restore did not start. Nothing was changed.
exit /b 1

:: ====================================================================
:: Back in the script the user started. BV_RC is the PowerShell step's exit
:: code; BV_HANDOFF says how far it got.
:: ====================================================================
:programs_returned
set "BV_H_phase="
set "BV_H_db="
set "BV_H_uploads="
set "BV_H_ready="
if exist "!BV_HANDOFF!" for /f "usebackq tokens=1,* delims==" %%A in ("!BV_HANDOFF!") do set "BV_H_%%A=%%B"
del /f /q "!BV_HANDOFF!" >nul 2>&1
if defined BV_H_ready goto :restore_ran
:: Steps 5 to 7 stopped: :prepare_phase has said why.
if defined BV_H_phase exit /b 1
>&2 echo ERROR: the backup !BV_FILE_NAME! did not pass the check (the reason is on the line above). Nothing was changed; BlackVault was not stopped.
exit /b 1
:restore_ran
set "BV_DB_SNAPSHOT=!BV_H_db!"
set "BV_UPLOADS_SNAPSHOT=!BV_H_uploads!"
call :snapshot_names
:: The command that removes this run's marker, as the messages below print it.
set "BV_CLEAR_CMD=docker compose run --rm -T --no-deps --user 0:0 --entrypoint /bin/sh -v "!CD!\backups:/bv-backups:ro" -v "!CD!\scripts\snapshot-restore.sh:/bv-snapshot-restore.sh:ro" blackvault /bv-snapshot-restore.sh clear-marker /app/uploads !BV_STAMP!"
if "!BV_RC!"=="0" goto :restore_done

:: What the restore program left behind:
::   started    its marker exists: the database step was reached.
::   complete   no marker, but .pre-restore-<time> holds a previous folder:
::              the program removes its marker only after everything is in
::              place, so the restore FINISHED and only its exit status was
::              lost.
::   untouched  neither: the database step was never reached.
::   unknown    the uploads folder is not there to look into (it is mounted
::              from somewhere other than <DATA_DIR>\uploads). Nothing is
::              rolled back blindly - on PostgreSQL that could put the old
::              records back under a restore that had in fact finished.
::              BlackVault is not started and the recovery file, whose step
::              2 asks inside a container, says what to do (as restore.sh).
:: scripts/snapshot-restore.sh applies the same rule again by itself, inside
:: the container: its uploads mode changes nothing after a
:: finished restore, and its sqlite mode nothing unless the marker exists.
set "BV_STATE=untouched"
if exist "!BV_HOST_UPLOADS!\.pre-restore-!BV_STAMP!\images\" set "BV_STATE=complete"
if exist "!BV_HOST_UPLOADS!\.pre-restore-!BV_STAMP!\documents\" set "BV_STATE=complete"
if exist "!BV_MARKER!" set "BV_STATE=started"
if not exist "!BV_HOST_UPLOADS!\" set "BV_STATE=unknown"
if "!BV_STATE!"=="unknown" goto :state_unknown
if not "!BV_STATE!"=="complete" goto :rollback
>&2 echo WARNING: the restore program ended with exit !BV_RC!, but it had FINISHED: its marker is gone and the previous folders are in .pre-restore-!BV_STAMP!. Nothing is rolled back. Its BLACKVAULT_FULL_RESTORE_OK line and the RESTORE entry in the audit log may be missing.

:restore_done
:: The restore program removes its marker as its last step. If that failed
:: (it says so in a warning and still exits 0), the marker is removed here,
:: as root in a container, BEFORE BlackVault is started: BlackVault refuses
:: to start while a marker exists. When the uploads folder is not there to
:: look into, the marker is removed without being seen (removing one that is
:: not there changes nothing). If it cannot be removed, BlackVault is not
:: started; the recovery file is replaced by one that says what is left to do
:: (the one written before the restore would put the old install back).
set "BV_NOT_REMOVED=its marker !BV_MARKER! could not be removed"
if exist "!BV_MARKER!" goto :restore_marker_seen
if exist "!BV_HOST_UPLOADS!\" goto :restore_marker_gone
>&2 echo The uploads folder !BV_HOST_UPLOADS! is not there to look into, so whether the restore left its marker is not known. Removing the marker if it is there...
set "BV_NOT_REMOVED=its marker, if it is still there (the uploads folder !BV_HOST_UPLOADS! is not there to look into), could not be removed"
goto :restore_clear_marker
:restore_marker_seen
>&2 echo The restore finished but left its marker !BV_MARKER!. Removing it...
:restore_clear_marker
%COMPOSE% run --rm -T --no-deps --user 0:0 --entrypoint /bin/sh -v "!CD!\backups:/bv-backups:ro" -v "!CD!\scripts\snapshot-restore.sh:/bv-snapshot-restore.sh:ro" blackvault /bv-snapshot-restore.sh clear-marker /app/uploads !BV_STAMP! 1>&2
if not errorlevel 1 goto :restore_marker_gone
call :write_marker_left
set "BV_WHERE_ELSE=The same is in !CD!\!BV_RECOVERY!."
if not defined BV_LEFT_WRITTEN set "BV_WHERE_ELSE=!CD!\!BV_RECOVERY! could not be rewritten: it still holds the steps written before the restore. Do NOT follow them; delete that file once BlackVault is running."
>&2 echo ERROR: the restore is complete and was NOT rolled back, but !BV_NOT_REMOVED!, and BlackVault refuses to start while that marker exists. BlackVault was NOT started. Do NOT run the recovery commands that were printed before the restore started: they would undo the restore. Remove the marker with:  !BV_CLEAR_CMD!  Then start BlackVault: docker compose up -d  !BV_WHERE_ELSE!
exit /b 1
:restore_marker_gone
del /f /q "!BV_RECOVERY!" >nul 2>&1
if exist "!BV_RECOVERY!" >&2 echo WARNING: could not delete !BV_RECOVERY!; delete it by hand, or the next restore will refuse to start.
>&2 echo Starting BlackVault...
%COMPOSE% up -d 1>&2
if not errorlevel 1 goto :restored
>&2 echo ERROR: the restore is complete and was NOT rolled back, but BlackVault did not start. Check the logs (docker compose logs blackvault) and start it by hand: docker compose up -d
exit /b 1
:restored
>&2 echo Restore complete.
>&2 echo   The photos and documents that were here before: [uploads folder]\.pre-restore-!BV_STAMP!\
>&2 echo   The snapshot taken before the restore: !BV_DB_SNAPSHOT! !BV_UPLOADS_SNAPSHOT!
>&2 echo   Both can be deleted once you have checked BlackVault.
exit /b 0

:: -- 8. The restore failed: put the install back ---------------------
:: The uploads FIRST: that removes the restore's staging folder, which frees
:: the space the database copy may need on a full disk. Then the database,
:: only if the restore had reached it.
:rollback
>&2 echo.
set "BV_ROLLED_BACK=1"
if "!BV_STATE!"=="started" >&2 echo The restore failed (exit !BV_RC!; the reason is above) after it had reached the database. Putting the uploads and the database back from the snapshot...
if not "!BV_STATE!"=="started" >&2 echo The restore failed (exit !BV_RC!; the reason is above) before it reached the database: the database is left alone. Checking the uploads against the snapshot...
%COMPOSE% run --rm -T --no-deps --user 0:0 --entrypoint /bin/sh -v "!CD!\backups:/bv-backups:ro" -v "!CD!\scripts\snapshot-restore.sh:/bv-snapshot-restore.sh:ro" blackvault /bv-snapshot-restore.sh uploads /app/uploads !BV_STAMP! !BV_UPLOADS_ARG! 1>&2
if errorlevel 1 set "BV_ROLLED_BACK="
if not "!BV_STATE!"=="started" goto :rollback_checked
if /i "!DB_PROVIDER!"=="sqlite" goto :rollback_sqlite
:: PostgreSQL: the dump is loaded into a NEW database first, in one
:: transaction. Only when that worked is the live database dropped and the
:: new one given its name.
%COMPOSE% up -d --wait db 1>&2
if errorlevel 1 goto :rollback_db_failed
%COMPOSE% exec -T db psql -q -v ON_ERROR_STOP=1 -U blackvault -d postgres -c "DROP DATABASE IF EXISTS blackvault_rollback WITH (FORCE)" -c "CREATE DATABASE blackvault_rollback OWNER blackvault" 1>&2
if errorlevel 1 goto :rollback_db_failed
%COMPOSE% exec -T db psql -q -v ON_ERROR_STOP=1 -U blackvault -d blackvault_rollback --single-transaction -f - < "!BV_DB_SNAPSHOT!" >nul
if errorlevel 1 goto :rollback_db_failed
%COMPOSE% exec -T db psql -q -v ON_ERROR_STOP=1 -U blackvault -d postgres -c "DROP DATABASE IF EXISTS blackvault WITH (FORCE)" -c "ALTER DATABASE blackvault_rollback RENAME TO blackvault" 1>&2
if errorlevel 1 goto :rollback_db_failed
goto :rollback_checked
:rollback_sqlite
%COMPOSE% run --rm -T --no-deps --user 0:0 --entrypoint /bin/sh -v "!CD!\backups:/bv-backups:ro" -v "!CD!\scripts\snapshot-restore.sh:/bv-snapshot-restore.sh:ro" blackvault /bv-snapshot-restore.sh sqlite /bv-backups/!BV_DB_SNAPSHOT_NAME! /app/data/vault.db /app/uploads !BV_STAMP! 1>&2
if errorlevel 1 goto :rollback_db_failed
goto :rollback_checked
:rollback_db_failed
set "BV_ROLLED_BACK="
:rollback_checked
if defined BV_ROLLED_BACK goto :rolled_back
goto :rollback_failed

:state_unknown
>&2 echo.
>&2 echo The restore failed (exit !BV_RC!; the reason is above), and how far it got could not be found out: the uploads folder !BV_HOST_UPLOADS! is not there to look into. Nothing is rolled back blindly.

:rollback_failed
>&2 echo ERROR: the restore failed AND the automatic rollback failed (see above). The install may be half restored. BlackVault was NOT started. What to do is in !CD!\!BV_RECOVERY!:
type "!BV_RECOVERY!" 1>&2
exit /b 1

:rolled_back
if not "!BV_STATE!"=="started" goto :marker_cleared
:: BlackVault refuses to start while the marker exists, so it is started only
:: once the marker is gone. The recovery file stays when it is not: its step 3
:: changes nothing that is already back, and ends by removing the marker.
%COMPOSE% run --rm -T --no-deps --user 0:0 --entrypoint /bin/sh -v "!CD!\backups:/bv-backups:ro" -v "!CD!\scripts\snapshot-restore.sh:/bv-snapshot-restore.sh:ro" blackvault /bv-snapshot-restore.sh clear-marker /app/uploads !BV_STAMP! 1>&2
if not errorlevel 1 goto :marker_cleared
>&2 echo ERROR: the restore failed (the reason is above). The database and the uploads were put back from the snapshot taken before it (!BV_DB_SNAPSHOT!), but the marker !BV_MARKER! could not be removed, and BlackVault refuses to start while that marker exists. BlackVault was NOT started. Remove the marker with:  !BV_CLEAR_CMD!  Then start BlackVault: docker compose up -d  and delete !CD!\!BV_RECOVERY! (while it exists, a new restore refuses to start).
exit /b 1
:marker_cleared
del /f /q "!BV_RECOVERY!" >nul 2>&1
if exist "!BV_RECOVERY!" >&2 echo WARNING: could not delete !BV_RECOVERY!; delete it by hand, or the next restore will refuse to start.
set "BV_DONE=It had not reached the database, which was not touched; the uploads were checked against the snapshot. Nothing is changed."
if "!BV_STATE!"=="started" set "BV_DONE=The database and the uploads were put back from the snapshot taken before it (!BV_DB_SNAPSHOT!), so nothing is changed."
>&2 echo Starting BlackVault...
%COMPOSE% up -d 1>&2
if not errorlevel 1 goto :rolled_back_started
>&2 echo ERROR: the restore failed (the reason is above). !BV_DONE! But BlackVault did not start again: start it by hand: docker compose up -d
exit /b 1
:rolled_back_started
>&2 echo ERROR: the restore failed (the reason is above). !BV_DONE! BlackVault was started again.
exit /b 1

:: ============================================================
:: Subroutines
:: ============================================================

:: :start_app_or_warn - starts BlackVault again after a refusal that changed
:: nothing; says so if it does not start.
:start_app_or_warn
%COMPOSE% up -d 1>&2
if errorlevel 1 >&2 echo WARNING: BlackVault did not start again; start it by hand: docker compose up -d
goto :eof

:: :snapshot_names - from BV_DB_SNAPSHOT and BV_UPLOADS_SNAPSHOT (paths under
:: backups\), the names the rollback commands use inside the container. With
:: no uploads snapshot recorded the last argument of the uploads rollback is
:: empty.
:snapshot_names
set "BV_DB_SNAPSHOT_NAME="
for %%F in ("!BV_DB_SNAPSHOT!") do set "BV_DB_SNAPSHOT_NAME=%%~nxF"
set "BV_UPLOADS_ARG="
set "BV_UPLOADS_SHOWN=(no uploads snapshot was recorded)"
if not defined BV_UPLOADS_SNAPSHOT goto :eof
for %%F in ("!BV_UPLOADS_SNAPSHOT!") do set "BV_UPLOADS_ARG=/bv-backups/%%~nxF"
set "BV_UPLOADS_SHOWN=!BV_UPLOADS_SNAPSHOT!"
goto :eof

:: :write_recovery - writes !BV_RECOVERY!, the file that says
:: where the snapshot is and exactly what to run to put it back. The same
:: steps as restore.sh's recovery_text. No exclamation mark may appear in
:: the text (delayed expansion is on). Step 3 is ONE command line joined with
:: ^&^& (restore.sh prints the same chain over several lines): clear-marker
:: removes the only thing that says "the database step was reached", so it
:: must never run after a part that failed. The PostgreSQL line starts with
:: a state test (psql is guarded by no script): a `for /f` over the state
:: command of step 2, then `if` its answer is started, with the whole chain
:: as the body of that `if`. The loop variable is written here with two
:: percent signs and reaches the file with one, which is what a Command
:: Prompt takes: the line is for pasting there, not into a batch file.
:write_recovery
del /f /q "!BV_RECOVERY!" >nul 2>&1
set "BV_RB=docker compose run --rm -T --no-deps --user 0:0 --entrypoint /bin/sh -v "!CD!\backups:/bv-backups:ro" -v "!CD!\scripts\snapshot-restore.sh:/bv-snapshot-restore.sh:ro" blackvault /bv-snapshot-restore.sh"
set "BV_PSQL=docker compose exec -T db psql -q -v ON_ERROR_STOP=1 -U blackvault"
>>"!BV_RECOVERY!" echo BlackVault restore !BV_STAMP!: RECOVERY
>>"!BV_RECOVERY!" echo.
>>"!BV_RECOVERY!" echo Written by restore.bat just before it started restoring !BV_FILE_NAME!.
>>"!BV_RECOVERY!" echo restore.bat deletes this file when the restore has succeeded, or when it has
>>"!BV_RECOVERY!" echo put everything back itself. A batch file cannot catch Ctrl-C or a closed
>>"!BV_RECOVERY!" echo window: if you are reading this and restore.bat is no longer running,
>>"!BV_RECOVERY!" echo BlackVault is stopped and the install may be HALF RESTORED. Do not just start
>>"!BV_RECOVERY!" echo it: put the install back as it was with the commands below.
>>"!BV_RECOVERY!" echo.
>>"!BV_RECOVERY!" echo The install as it was before the restore is in this snapshot:
>>"!BV_RECOVERY!" echo   database: !BV_DB_SNAPSHOT!
>>"!BV_RECOVERY!" echo   uploads:  !BV_UPLOADS_SHOWN!
>>"!BV_RECOVERY!" echo.
>>"!BV_RECOVERY!" echo Run these in a Command Prompt, from "!CD!", in this order.
>>"!BV_RECOVERY!" echo.
>>"!BV_RECOVERY!" echo 1. Make sure the restore is no longer running. The second command must list
>>"!BV_RECOVERY!" echo    nothing before you go on ('No such container' from the first is fine):
>>"!BV_RECOVERY!" echo   docker stop !BV_CONTAINER!
>>"!BV_RECOVERY!" echo   docker ps -a --filter name=!BV_CONTAINER!
>>"!BV_RECOVERY!" echo   docker compose stop blackvault
>>"!BV_RECOVERY!" echo.
>>"!BV_RECOVERY!" echo 2. See how far the restore got. This prints one word:
>>"!BV_RECOVERY!" echo   !BV_RB! state /app/uploads !BV_STAMP!
>>"!BV_RECOVERY!" echo    complete   The restore FINISHED: the records and the files are the backup's.
>>"!BV_RECOVERY!" echo               There is nothing to put back. (The program's OK line and the
>>"!BV_RECOVERY!" echo               RESTORE entry in the audit log may be missing.) The commands of
>>"!BV_RECOVERY!" echo               step 3 change nothing in this state; you can go to step 4.
>>"!BV_RECOVERY!" echo    started    The restore had reached the database and did not finish. Step 3
>>"!BV_RECOVERY!" echo               puts the photos, the documents and the database back.
>>"!BV_RECOVERY!" echo    untouched  The restore never reached the database. Step 3 only removes its
>>"!BV_RECOVERY!" echo               work folder and checks the photos and documents.
>>"!BV_RECOVERY!" echo.
if /i "!DB_PROVIDER!"=="sqlite" goto :write_recovery_sqlite
>>"!BV_RECOVERY!" echo 3. Put it back. Step 2 says which of the two to run.
>>"!BV_RECOVERY!" echo    PostgreSQL: the next line ONLY if step 2 printed: started
>>"!BV_RECOVERY!" echo    (in any other state it would replace a database the restore did not
>>"!BV_RECOVERY!" echo    leave half done). It is ONE command line, joined with ^&^&: each part runs
>>"!BV_RECOVERY!" echo    only if every part before it worked, so the marker is cleared (the last
>>"!BV_RECOVERY!" echo    part) only when everything is back. If it stops with an ERROR, fix what
>>"!BV_RECOVERY!" echo    it says and run the whole line again; never run its last part by itself.
>>"!BV_RECOVERY!" echo    The line asks for the state again first, and does nothing unless that
>>"!BV_RECOVERY!" echo    prints started.
>>"!BV_RECOVERY!" echo   for /f %%S in ('!BV_RB! state /app/uploads !BV_STAMP!') do if "%%S"=="started" !BV_RB! uploads /app/uploads !BV_STAMP! !BV_UPLOADS_ARG! ^&^& docker compose up -d --wait db ^&^& !BV_PSQL! -d postgres -c "DROP DATABASE IF EXISTS blackvault_rollback WITH (FORCE)" -c "CREATE DATABASE blackvault_rollback OWNER blackvault" ^&^& !BV_PSQL! -d blackvault_rollback --single-transaction -f - ^< "!BV_DB_SNAPSHOT!" ^&^& !BV_PSQL! -d postgres -c "DROP DATABASE IF EXISTS blackvault WITH (FORCE)" -c "ALTER DATABASE blackvault_rollback RENAME TO blackvault" ^&^& !BV_RB! clear-marker /app/uploads !BV_STAMP!
>>"!BV_RECOVERY!" echo    If step 2 printed untouched or complete, this line and nothing else (it
>>"!BV_RECOVERY!" echo    removes the work folder of the restore and checks the photos and documents):
>>"!BV_RECOVERY!" echo   !BV_RB! uploads /app/uploads !BV_STAMP! !BV_UPLOADS_ARG!
goto :write_recovery_tail
:write_recovery_sqlite
>>"!BV_RECOVERY!" echo 3. Put it back. The next line is ONE command line, joined with ^&^&: each
>>"!BV_RECOVERY!" echo    part runs only if every part before it worked, so the marker is cleared
>>"!BV_RECOVERY!" echo    (the last part) only when everything is back. If it stops with an ERROR,
>>"!BV_RECOVERY!" echo    fix what it says and run the whole line again; never run its last part by
>>"!BV_RECOVERY!" echo    itself. Each part looks at the state itself and changes only what that
>>"!BV_RECOVERY!" echo    state needs.
>>"!BV_RECOVERY!" echo   !BV_RB! uploads /app/uploads !BV_STAMP! !BV_UPLOADS_ARG! ^&^& !BV_RB! sqlite /bv-backups/!BV_DB_SNAPSHOT_NAME! /app/data/vault.db /app/uploads !BV_STAMP! ^&^& !BV_RB! clear-marker /app/uploads !BV_STAMP!
:write_recovery_tail
>>"!BV_RECOVERY!" echo.
>>"!BV_RECOVERY!" echo 4. Start BlackVault, check it, then delete this file:
>>"!BV_RECOVERY!" echo   docker compose up -d
>>"!BV_RECOVERY!" echo   del "!BV_RECOVERY!"
goto :eof

:: :old_marker_named / :old_marker_listed - one leftover marker, in BV_ONE:
:: its file name (from the host) or its stamp (a line the
:: container printed; the line BV-MARKERS-ASKED says the question worked).
:: Adds it to BV_OLD_MARKERS and its clear-marker command to BV_OLD_CMDS,
:: joined with ^&^& so that the whole is one command line. The stamp is quoted
:: in the command: a hand-made name may hold a space.
:old_marker_named
:: The stamp is the name without ".restore-" (9 characters) and ".db-started" (11).
set "BV_ONE=!BV_ONE:~9,-11!"
goto :old_marker_add
:old_marker_listed
if "!BV_ONE!"=="BV-MARKERS-ASKED" set "BV_MARKERS_ASKED=1"
if "!BV_ONE!"=="BV-MARKERS-ASKED" goto :eof
:old_marker_add
if not defined BV_ONE goto :eof
set /a BV_OLD_COUNT+=1
if defined BV_OLD_MARKERS set "BV_OLD_MARKERS=!BV_OLD_MARKERS!, "
set "BV_OLD_MARKERS=!BV_OLD_MARKERS!!BV_OLD_WHERE!.restore-!BV_ONE!.db-started"
if defined BV_OLD_CMDS set "BV_OLD_CMDS=!BV_OLD_CMDS! && "
set "BV_OLD_CMDS=!BV_OLD_CMDS!docker compose run --rm -T --no-deps --user 0:0 --entrypoint /bin/sh -v "!CD!\backups:/bv-backups:ro" -v "!CD!\scripts\snapshot-restore.sh:/bv-snapshot-restore.sh:ro" blackvault /bv-snapshot-restore.sh clear-marker /app/uploads "!BV_ONE!""
goto :eof

:: :write_marker_left - replaces !BV_RECOVERY! when the restore FINISHED and
:: only its marker could not be removed: the same text as restore.sh's
:: marker_left_text. No exclamation mark may appear in the text. It is
:: written to a file beside the recovery file (its first line with a single
:: redirection, which empties whatever was there), read back, and moved over
:: it, so the
:: recovery file is always one whole text: the new one, or - when this fails,
:: and then BV_LEFT_WRITTEN stays undefined - the one written before the
:: restore.
:write_marker_left
set "BV_LEFT_WRITTEN="
set "BV_LEFT_NEW=!BV_RECOVERY!.new"
>"!BV_LEFT_NEW!" echo BlackVault restore !BV_STAMP!: ONE STEP LEFT
>>"!BV_LEFT_NEW!" echo.
>>"!BV_LEFT_NEW!" echo restore.bat restored !BV_FILE_NAME! completely: the records and the files are the
>>"!BV_LEFT_NEW!" echo backup's, and nothing has to be put back. Only the marker of the restore,
>>"!BV_LEFT_NEW!" echo   !BV_MARKER!
>>"!BV_LEFT_NEW!" echo could not be removed. BlackVault refuses to start while that marker exists,
>>"!BV_LEFT_NEW!" echo so restore.bat did not start it.
>>"!BV_LEFT_NEW!" echo.
>>"!BV_LEFT_NEW!" echo Do NOT run the recovery commands that restore.bat printed before the restore
>>"!BV_LEFT_NEW!" echo started (they may still be on your screen): they would put the old install
>>"!BV_LEFT_NEW!" echo back and undo the restore.
>>"!BV_LEFT_NEW!" echo.
>>"!BV_LEFT_NEW!" echo Run these in a Command Prompt, from "!CD!", in this order.
>>"!BV_LEFT_NEW!" echo.
>>"!BV_LEFT_NEW!" echo 1. Remove the marker:
>>"!BV_LEFT_NEW!" echo   !BV_CLEAR_CMD!
>>"!BV_LEFT_NEW!" echo.
>>"!BV_LEFT_NEW!" echo 2. Start BlackVault, check it, then delete this file (while it exists, a new
>>"!BV_LEFT_NEW!" echo    restore refuses to start):
>>"!BV_LEFT_NEW!" echo   docker compose up -d
>>"!BV_LEFT_NEW!" echo   del "!BV_RECOVERY!"
>>"!BV_LEFT_NEW!" echo.
>>"!BV_LEFT_NEW!" echo The install as it was before the restore is still in this snapshot:
>>"!BV_LEFT_NEW!" echo   database: !BV_DB_SNAPSHOT!
>>"!BV_LEFT_NEW!" echo   uploads:  !BV_UPLOADS_SHOWN!
>>"!BV_LEFT_NEW!" echo The photos and documents that were here before are also in
>>"!BV_LEFT_NEW!" echo [uploads folder]\.pre-restore-!BV_STAMP!\.
:: A batch file does not stop on a failed redirection, so the work file is
:: read back: its last line must be there before it replaces the recovery
:: file, and afterwards the recovery file must start with the new heading.
findstr /c:".pre-restore-!BV_STAMP!" "!BV_LEFT_NEW!" >nul 2>&1
if errorlevel 1 goto :marker_left_not_written
move /y "!BV_LEFT_NEW!" "!BV_RECOVERY!" >nul 2>&1
findstr /b /c:"BlackVault restore !BV_STAMP!: ONE STEP LEFT" "!BV_RECOVERY!" >nul 2>&1
if errorlevel 1 goto :marker_left_not_written
set "BV_LEFT_WRITTEN=1"
goto :eof
:marker_left_not_written
del /f /q "!BV_LEFT_NEW!" >nul 2>&1
goto :eof

:: :run_with_passphrase - reads the passphrase ONCE, then: starts
:: docker with the arguments in BV_DOCKER_ARGS (the check) with it on standard
:: input, the check's standard output sent to standard error; if that exits
:: 0, runs the script named in BV_BETWEEN with `cmd /d /s /c` (this script
:: again: :prepare_phase); if that exits 0, starts docker with the arguments
:: in BV_DOCKER_ARGS_2 (the restore) with the
:: passphrase on standard input. BV_RC is the exit code of the docker call
:: that failed, 1 if :prepare_phase stopped, 0 if all three worked. The
:: PowerShell line is backup.bat's, character for character (see step 6
:: there for the details that matter): change both together. BV_MODE is
:: always `verify` here, so it asks once, not twice.
:run_with_passphrase
powershell -NoProfile -Command "$ErrorActionPreference = 'Stop'; try { if ($env:BV_PASSFILE) { $bytes = [IO.File]::ReadAllBytes($env:BV_PASSFILE) } else { if ([Console]::IsInputRedirected) { [Console]::Error.WriteLine('ERROR: no passphrase: standard input is not a console, so there is nobody to ask. Use --passphrase-file <path>. Nothing was done.'); exit 1 }; $m = [Runtime.InteropServices.Marshal]; $p1 = $m::PtrToStringUni($m::SecureStringToGlobalAllocUnicode((Read-Host 'Backup passphrase' -AsSecureString))); if ($p1.Length -eq 0) { [Console]::Error.WriteLine('ERROR: the passphrase is empty. Nothing was done.'); exit 1 }; if ($env:BV_MODE -ne 'verify') { $p2 = $m::PtrToStringUni($m::SecureStringToGlobalAllocUnicode((Read-Host 'Repeat the passphrase' -AsSecureString))); if ($p1 -cne $p2) { [Console]::Error.WriteLine('ERROR: the two passphrases do not match. Nothing was done.'); exit 1 } }; $bytes = [Text.Encoding]::UTF8.GetBytes($p1) }; $docker = @(Get-Command docker -CommandType Application)[0].Path; $calls = @($env:BV_DOCKER_ARGS); if ($env:BV_DOCKER_ARGS_2) { $calls += $env:BV_DOCKER_ARGS_2 }; $limit = 0; if ($env:BV_LIMIT) { $limit = [int]$env:BV_LIMIT }; if ([Console]::InputEncoding.GetPreamble().Length -gt 0) { [Console]::InputEncoding = New-Object Text.UTF8Encoding $false }; for ($i = 0; $i -lt $calls.Count; $i++) { if ($i -eq 1) { $between = New-Object Diagnostics.ProcessStartInfo; $between.FileName = $env:ComSpec; $q = [string][char]34; $between.Arguments = '/d /s /c ' + $q + $q + $env:BV_BETWEEN + $q + $q; $between.UseShellExecute = $false; $b = [Diagnostics.Process]::Start($between); $b.WaitForExit(); if ($b.ExitCode -ne 0) { exit 1 } }; $psi = New-Object Diagnostics.ProcessStartInfo; $psi.FileName = $docker; $psi.Arguments = $calls[$i]; $psi.UseShellExecute = $false; $psi.RedirectStandardInput = $true; $toErr = ($calls.Count -gt 1) -and ($i -eq 0); if ($toErr) { $psi.RedirectStandardOutput = $true }; $p = [Diagnostics.Process]::Start($psi); $pipe = $p.StandardInput.BaseStream; $pipe.Write($bytes, 0, $bytes.Length); $pipe.Flush(); $pipe.Close(); if ($toErr) { $err = [Console]::OpenStandardError(); $p.StandardOutput.BaseStream.CopyTo($err); $err.Flush() }; if ($limit -gt 0) { if (-not $p.WaitForExit($limit * 1000)) { try { $p.Kill() } catch { }; [Console]::Error.WriteLine('ERROR: the backup did not finish within ' + $limit + ' seconds (BLACKVAULT_BACKUP_TIMEOUT). It may still be running inside the container.'); exit 1 } } else { $p.WaitForExit() }; if ($p.ExitCode -ne 0) { exit $p.ExitCode } }; exit 0 } catch { [Console]::Error.WriteLine('ERROR: could not run docker: ' + $_.Exception.Message); exit 1 }"
set "BV_RC=!errorlevel!"
goto :eof

:: Mirrors :provider_from_env in scripts\db-snapshot.bat and update.bat (and
:: provider_from_env in scripts/compose-provider.sh): change them together.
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

:: A caller jumps here when :env_value refused the line it asked for (the
:: Note saying how to write it is already printed): no default is used.
:env_unreadable
>&2 echo ERROR: .env holds a line this script does not read: see the Note above. Nothing was done.
exit /b 1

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

:: Mirrors require_compose / compose_version_ok in scripts/compose-provider.sh
:: and the identical :require_compose in install.bat / update.bat / rotate-key.bat -
:: change all four .bat files and the .sh together. Sets COMPOSE=docker compose when
:: `docker compose version --short` is at least 2.20, else leaves COMPOSE
:: undefined and _CV holding the version found.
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
