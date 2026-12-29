@echo off
rem demos-install.bat: run on YOUR Windows computer, not on the VPS.
rem Sets up a VPS as a Demos node, checks it for updates, reconnects to a running setup, adds Telegram
rem alerts, adds a VPS to your fleet, and augments the security of any Demos node VPS.
rem Nothing to download or copy by hand. In Command Prompt:
rem   curl -fsSLo "%TEMP%\demos-install.bat" https://raw.githubusercontent.com/pallytin88/demos-node-tools/main/demos-install.bat && "%TEMP%\demos-install.bat"
rem (The Demos Network Node Launcher app runs this same file, after checking its signature.)
rem Offline or testing: put demos-node-setup.sh next to this file and run  demos-install.bat --local
setlocal EnableExtensions
rem Remember where this file is before SHIFT, which also moves %0
set "SELF=%~f0"
set "SELFDIR=%~dp0"
if /i "%~1"=="--window" goto :inwindow
start "Demos node installer" cmd /k call "%~f0" --window %*
exit /b
:inwindow
shift
title Demos node installer
for /f %%e in ('echo prompt $E^| cmd') do set "ESC=%%e"

rem Filled in by publish.sh
set "TOOLS_REPO=pallytin88/demos-node-tools"
set "TOOLS_BRANCH=main"
set "TOOLS_SIGNER=ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIM08adFbiScqQbu5Z/hOUk9ZGW5GGSDp7/o/QJErNSQi"

set "RAW=https://raw.githubusercontent.com/%TOOLS_REPO%/%TOOLS_BRANCH%"
set "KEY=%USERPROFILE%\.ssh\id_ed25519"
set "LOCAL="
if /i "%~1"=="--local" set "LOCAL=1"
if "%TOOLS_REPO:~0,17%"=="YOUR-GITHUB-NAME/" set "LOCAL=1"
where ssh >nul 2>nul || goto :nossh

echo.
echo   Demos node installer
if defined LOCAL echo   ^(local mode: uses demos-node-setup.sh from this folder^)
call :checkself
set "MAINNET_OPEN=no"
rem optional password on this menu (option 14), asked before anything else is done
set "LOCK=%USERPROFILE%\demos-fleet\installer.lock"
set "RECOVERY=%USERPROFILE%\demos-fleet\installer.recovery"
call :unlock
if not "%UNLOCKED%"=="1" goto :end
if defined LOCAL goto :menu
call :fleetupdate
curl -fsSL --max-time 10 -o "%TEMP%\demos-mainnet-status.txt" %RAW%/mainnet-status >nul 2>nul && findstr /b /c:"MAINNET_OPEN=yes" "%TEMP%\demos-mainnet-status.txt" >nul && set "MAINNET_OPEN=yes"
call :readycheck

:menu
echo.
echo   What would you like to do?
echo     1^) Set up a node ^(a new VPS, or run the setup again on one^)
echo     2^) Check for updates ^(Tool updates, or Node Update ^(from DEMOS Team^)^)
echo     3^) Reconnect to a setup that's running
echo     4^) Set up Telegram Monitoring
echo     5^) Add a VPS to my fleet
echo     6^) Augment node security ^(see what is on for each server, and turn items on or off^)
if "%MAINNET_OPEN%"=="yes" echo     7^) Stake Node NFT
if "%MAINNET_OPEN%"=="yes" echo     8^) Move to Beta Mainnet ^(for nodes on testnet^)
if not "%MAINNET_OPEN%"=="yes" if defined ESC echo %ESC%[90m    7^) Stake Node NFT   Coming Soon!%ESC%[0m
if not "%MAINNET_OPEN%"=="yes" if not defined ESC echo     7^) Stake Node NFT   Coming Soon!
if not "%MAINNET_OPEN%"=="yes" if defined ESC echo %ESC%[90m    8^) Move to Beta Mainnet   Coming Soon!%ESC%[0m
if not "%MAINNET_OPEN%"=="yes" if not defined ESC echo     8^) Move to Beta Mainnet   Coming Soon!
echo     9^) Node dashboard ^(live web page of your fleet, on this computer^)
echo    10^) Back up your node key and SSH key
echo    11^) Restore from a backup ^(node identity, or SSH key^)
echo    12^) Shut down or restart a node ^(asks for its password^)
echo    13^) Command list ^(what to type on your server^)
echo    14^) Password Protect Installer
echo     q^) Quit
set "CHOICE="
set /p "CHOICE=  Choose 1-14 or q: "
if "%CHOICE%"=="1" goto :setup
if "%CHOICE%"=="2" goto :checkupd
if "%CHOICE%"=="3" goto :reconnect
if "%CHOICE%"=="4" goto :telegram
if "%CHOICE%"=="5" goto :addfleet
if "%CHOICE%"=="6" goto :security
if "%CHOICE%"=="7" goto :stake
if "%CHOICE%"=="8" goto :mainnet
if "%CHOICE%"=="9" goto :dashboard
if "%CHOICE%"=="10" goto :backupkeys
if "%CHOICE%"=="11" goto :restore
if "%CHOICE%"=="12" goto :nodepower
if "%CHOICE%"=="13" goto :cmdlist
if "%CHOICE%"=="14" goto :password
if /i "%CHOICE%"=="q" goto :end
echo   Type a number from 1 to 14, or q.
goto :menu

rem ======================================================================= 1. set up a node
:setup
if not defined LOCAL goto :setup2
cd /d "%SELFDIR%"
if exist "demos-node-setup.sh" goto :setup2
echo.
echo   demos-node-setup.sh is not in this folder: "%SELFDIR%"
echo   Put both files in the same folder and run this again.
goto :end
:setup2
call :askserver || goto :menu
set "RE=n"
set /p "RE=  Was this IP used by an older server, or did you reinstall it? [y/N]: "
if /i "%RE:~0,1%"=="y" call :forget

echo.
echo ==^> 1/4  Your SSH key
call :ensurekey

echo.
echo ==^> 2/4  Logging in to the VPS
rem Asked first: a server set up with this script refuses root, and failed root logins count
rem towards its fail2ban block (3 failures in 10 minutes = 1 hour).
set "LOGIN=root"
set "RUN=bash /root/demos-node-setup.sh"
set "DONE_BEFORE=n"
set /p "DONE_BEFORE=  Was this VPS already set up with the Demos setup script before? [y/N]: "
if /i not "%DONE_BEFORE:~0,1%"=="y" goto :rootlogin
call :asknodeuser || goto :end
set "RUN=sudo bash ~/demos-node-setup.sh"
echo   The setup will ask for the password of %LOGIN% ^(your node user, not root^).
goto :check

:rootlogin
ssh %OPTS% -o BatchMode=yes root@%IP% true >nul 2>nul && goto :rootok
echo   Enter the password for 'root', the VPS's main admin account ^(from your provider^).
echo   This is not a node user's password. Nothing shows as you type.
type "%KEY%.pub" | ssh %OPTS% root@%IP% "mkdir -p ~/.ssh && chmod 700 ~/.ssh && cat >> ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys"
ssh %OPTS% -o BatchMode=yes root@%IP% true >nul 2>nul && goto :rootkeyok
echo   Couldn't log in as root. Check the IP, port and password.
echo   If this VPS was set up with the Demos script before, root login is off: run this again and answer y to 'already set up'.
echo   If it says the host key changed, run this again and answer y to the 'older server' question.
goto :end
:rootkeyok
echo   Key login works
goto :check
:rootok
echo   Your key already works for root@%IP%

:check
rem Existing node? The setup shows it and asks: keep it, overwrite it with a fresh copy, or cancel
set "FOUNDFILE=%TEMP%\demos-found-node.txt"
ssh %OPTS% -o BatchMode=yes %LOGIN%@%IP% "for d in /home/*/node; do [ -d $d/.git ] || [ -f $d/.demos_identity ] && echo '    '$d; done" > "%FOUNDFILE%" 2>nul
set "FOUND="
for /f "usebackq delims=" %%d in ("%FOUNDFILE%") do set "FOUND=1"
if not defined FOUND goto :fetch
echo.
echo ==^> Existing Demos node found
type "%FOUNDFILE%"
echo   The setup will show its details and ask what to do with it:
echo     1. keep it and update the setup around it: identity, .env and database stay,
echo     2. overwrite it with a fresh copy: identity, .env and peer list backed up first, or
echo     3. cancel.

:fetch
echo.
if defined LOCAL goto :copylocal
echo ==^> 3/4  The VPS downloads the latest setup script from GitHub
rem Same commands as in demos-install.sh. The VPS checks the signature and checksum itself.
set "FETCHFILE=demos-node-setup.sh"
call :remotefetch && goto :start
echo   The download on the VPS failed ^(see the message above^).
echo   Check that the VPS can reach github.com, then run this again.
goto :end

:copylocal
echo ==^> 3/4  Copying the setup script from this computer
scp -P %PORT% -o StrictHostKeyChecking=accept-new -q demos-node-setup.sh %LOGIN%@%IP%:demos-node-setup.sh || goto :copyfail
ssh %OPTS% %LOGIN%@%IP% "sed -i 's/\r$//' ~/demos-node-setup.sh && bash -n ~/demos-node-setup.sh" || goto :copyfail
echo   Copied to ~/demos-node-setup.sh on the VPS
goto :start
:copyfail
echo   The copy failed or arrived damaged. Run this again.
goto :end

:start
echo.
echo ==^> 4/4  Starting the setup on the VPS
echo   The setup runs in a tmux session called 'demos-setup' on the VPS. If your connection
echo   drops, it keeps running: run the installer again and choose 'Reconnect'.
pause
ssh -t %OPTS% %LOGIN%@%IP% "command -v tmux >/dev/null || { echo Installing tmux...; sudo apt-get -o DPkg::Lock::Timeout=600 install -y tmux >/dev/null; }; tmux new-session -A -s demos-setup '%RUN%; echo; echo Setup finished. Type exit to close this window.; exec bash'"
echo.
echo   Back on your computer. To run the node:
echo     1. Log in as your node user, then run:  byobu
echo     2. Start the node:  ~/start-mainnet.sh   ^(F6 leaves it running^)
echo   DEMOS NFT holders: after syncing has completed ^(TG bot /status, or demos-mainnet status^),
echo   choose 7 to stake your NFT.
goto :end

rem ============================================================== 2. check a node for updates
:checkupd
if not defined LOCAL goto :checkupd2
echo   Update checks need the GitHub repository ^(this copy runs in --local mode^).
goto :menu
:checkupd2
set "FCONF=%USERPROFILE%\demos-fleet\fleet.conf"
set "WHICH=a"
if not exist "%FCONF%" set "WHICH=o"
if exist "%FCONF%" echo     a^) Tool updates: all nodes in your fleet
echo     o^) Tool updates: one node, by its IP
echo     n^) Node Update ^(from DEMOS Team^): one server at a time, asks for its password
set /p "WHICH=  Check which? [%WHICH%]: "
if /i "%WHICH:~0,1%"=="n" goto :nodesw
if /i "%WHICH:~0,1%"=="o" goto :checkone
if not exist "%FCONF%" goto :checkone

rem ---- whole fleet: no passwords, the nodes allow "demos-update --check" and "--quiet"
set "WAITFILE=%TEMP%\demos-waiting.txt"
type nul > "%WAITFILE%"
set "NOTCHK="
echo.
echo ==^> Checking your fleet for updates
set "FLEETACTION=fleetcheck1"
call :fleetparse
echo.
for %%z in ("%WAITFILE%") do if %%~zz==0 goto :fleetnone
type "%WAITFILE%"
set "ANS=y"
set /p "ANS=  Install the tool updates on the nodes above now? The nodes keep running. [Y/n]: "
if /i "%ANS:~0,1%"=="n" goto :fleetdone
for /f "usebackq tokens=1-4" %%a in ("%WAITFILE%") do call :fleetinstall %%a %%b %%c %%d
goto :fleetdone
:fleetnone
echo   No tool updates waiting on the nodes that could be checked.
:fleetdone
if defined NOTCHK echo   Not checked:%NOTCHK%
goto :menu

:nodesw
set "NODEUPD=sudo /usr/local/sbin/demos-update --quiet; grep -q team-update /usr/local/bin/demos-mainnet || { echo This server does not have the update command yet: update its helper tools first.; exit 42; }; demos-mainnet update-node"
echo   Node Update from DEMOS Team: their newest code. Do it when the team says to. Each server asks for its password.
if not exist "%FCONF%" goto :nodeswone
echo     a^) Every node in your fleet, one at a time
echo     o^) One node, by its IP
set "HOW=o"
set /p "HOW=  Which? [o]: "
if /i not "%HOW:~0,1%"=="a" goto :nodeswone
set "LISTFILE=%TEMP%\demos-fleet-nodes.txt"
type nul > "%LISTFILE%"
set "FLEETACTION=fleetlist"
call :fleetparse
set "FLEETACTION="
set "STOPPED="
for /f "usebackq tokens=1-4" %%a in ("%LISTFILE%") do call :nodeupd %%a %%b %%c %%d
if not defined STOPPED echo   Done
goto :menu
:nodeswone
call :askserver || goto :menu
call :ensurekey
call :asknodeuser || goto :menu
ssh -t -o ServerAliveInterval=30 %OPTS% %LOGIN%@%IP% "%NODEUPD%"
if errorlevel 1 echo   ! The update did not finish ^(see above^). If the connection dropped it may still be running: check with demos-mainnet status.
goto :menu

:nodeupd
if defined STOPPED exit /b 0
echo.
echo ==^> %1 ^(%2^)
ssh -t -p %4 -o ServerAliveInterval=30 -o StrictHostKeyChecking=accept-new -o ConnectTimeout=15 %3@%2 "%NODEUPD%"
if not errorlevel 1 exit /b 0
echo   ! Stopped at %1, so the remaining nodes were not touched.
echo     If the connection dropped, the update may still be running there: check with demos-mainnet status.
set "STOPPED=1"
exit /b 0

:nodepower
echo     1^) Start node
echo     2^) Shut down node
set "ACT="
set /p "ACT=  Choose 1 or 2 (Enter to go back): "
set "PWRCMD="
if "%ACT%"=="1" set "PWRCMD=startup"
if "%ACT%"=="2" set "PWRCMD=shutdown"
if not defined PWRCMD goto :menu
set "NODEPWR=sudo /usr/local/sbin/demos-update --quiet; grep -q node-startup /usr/local/bin/demos-mainnet || { echo Update the helper tools on this server first, option 2.; exit 42; }; demos-mainnet %PWRCMD%"
for /f "delims==" %%v in ('set PWR_ 2^>nul') do set "%%v="
set "PWRN=0"
set "FCONF=%USERPROFILE%\demos-fleet\fleet.conf"
if not exist "%FCONF%" goto :powerip
set "LISTFILE=%TEMP%\demos-fleet-nodes.txt"
type nul > "%LISTFILE%"
set "FLEETACTION=fleetlist"
call :fleetparse
set "FLEETACTION="
echo   Which node?
for /f "usebackq tokens=1-4" %%a in ("%LISTFILE%") do call :powerlist %%a %%b %%c %%d
echo     o^) Another server, by its IP
set "PICK="
set /p "PICK=  Choose (Enter to go back): "
if not defined PICK goto :menu
if /i "%PICK%"=="o" goto :powerip
set "SEL="
call set "SEL=%%PWR_%PICK%%%"
if not defined SEL goto :menu
call :ensurekey
for /f "tokens=1-4" %%a in ("%SEL%") do call :powerrun %%a %%b %%c %%d
goto :menu
:powerip
call :askserver || goto :menu
call :ensurekey
call :asknodeuser || goto :menu
echo   It asks for this server's node user password.
ssh -t -o ServerAliveInterval=30 %OPTS% %LOGIN%@%IP% "%NODEPWR%"
if errorlevel 1 echo   ! Not done, or it could not be confirmed ^(see above^).
goto :menu

:powerlist
set /a PWRN+=1
set "PWR_%PWRN%=%1 %2 %3 %4"
echo     %PWRN%^) %1 ^(%2^)
exit /b 0

:powerrun
echo   %1: it asks for this server's node user password.
ssh -t -p %4 -o ServerAliveInterval=30 -o StrictHostKeyChecking=accept-new -o ConnectTimeout=15 %3@%2 "%NODEPWR%"
if errorlevel 1 echo   ! Not done, or it could not be confirmed ^(see above^).
exit /b 0

:cmdlist
rem the same list as: demos-mainnet commands
echo.
echo Log in to your server first:   ssh USER@SERVER-IP   ^(USER is your node user^)
echo.
echo CHECK THE NODE
echo   demos-mainnet status           synced, ready, validating
echo   demos-monitor --status         full report ^(needs Telegram Monitoring^)
echo   docker logs -f --tail 100 demos-node_54550
echo                                  live log; Ctrl+C closes only this view
echo.
echo START AND STOP ^(asks for your password^)
echo   demos-mainnet startup          start a stopped node
echo   demos-mainnet shutdown         shut it down
echo.
echo UPDATES
echo   demos-mainnet update-node      the Demos team's node update
echo   sudo demos-update              update these helper tools
echo.
echo OTHER
echo   demos-mainnet stake            stake your Node NFT
echo   sudo demos-autostart status    start-after-reboot: status, on or off
echo   byobu                          open byobu; F2 new tab, F6 leave it
echo                                  ^(Ctrl+C on a node started there STOPS it^)
echo   /status                        send this to your Telegram bot
echo.
set "BACK="
set /p "BACK=  Press Enter to go back to the menu: "
goto :menu

:password
if not exist "%LOCK%" goto :passnew
echo     1^) Change the password
echo     2^) Remove the password
set "ACT="
set /p "ACT=  Choose 1 or 2 (Enter to go back): "
if not "%ACT%"=="1" if not "%ACT%"=="2" goto :menu
echo   First your current password ^(at "Enter passphrase"^):
ssh-keygen -y -f "%LOCK%" >nul 2>nul
if "%ERRORLEVEL%"=="0" goto :passok
if not exist "%RECOVERY%" goto :passwrong
echo   That isn't the password. Forgot it? Type your recovery code, with its dashes ^(Enter to cancel^):
ssh-keygen -y -f "%RECOVERY%" >nul 2>nul
if not "%ERRORLEVEL%"=="0" goto :passwrong
:passok
if "%ACT%"=="1" goto :passnew
del /q "%LOCK%"
if exist "%RECOVERY%" del /q "%RECOVERY%"
echo   Password removed.
goto :menu
:passwrong
echo   ! Not accepted. Nothing was changed.
goto :menu
:passnew
call :setpass
goto :menu

:setpass
rem written to a temporary file first, so a cancelled change keeps the old one
if not exist "%USERPROFILE%\demos-fleet\" mkdir "%USERPROFILE%\demos-fleet"
if exist "%LOCK%.new" del /q "%LOCK%.new"
echo   Type the new password twice ^(at least 5 characters; nothing shows as you type^).
ssh-keygen -q -t ed25519 -C installer-lock -f "%LOCK%.new"
if not "%ERRORLEVEL%"=="0" goto :passfail
if exist "%LOCK%.new.pub" del /q "%LOCK%.new.pub"
ssh-keygen -y -P "" -f "%LOCK%.new" >nul 2>nul
if "%ERRORLEVEL%"=="0" goto :passempty
move /y "%LOCK%.new" "%LOCK%" >nul
echo   Password set. You'll be asked for it each time the installer opens.
echo   It locks this menu only: also lock your computer.
call :newcode
exit /b 0
:passempty
del /q "%LOCK%.new"
echo   ! An empty password protects nothing. Nothing was changed.
exit /b 0
:passfail
if exist "%LOCK%.new" del /q "%LOCK%.new"
echo   ! Nothing was changed.
exit /b 0

:newcode
rem shown once; only a file it opens is kept
set "CODE="
for /f %%c in ('powershell -NoProfile -Command "[guid]::NewGuid().ToString()"') do set "CODE=%%c"
if exist "%RECOVERY%" del /q "%RECOVERY%"
if not defined CODE goto :nocode
set "CODE=%CODE:~0,23%"
ssh-keygen -q -t ed25519 -C installer-recovery -N "%CODE%" -f "%RECOVERY%"
if not "%ERRORLEVEL%"=="0" goto :nocode
if exist "%RECOVERY%.pub" del /q "%RECOVERY%.pub"
echo.
echo   YOUR RECOVERY CODE ^(shown only now^):   %CODE%
echo   Write it down and keep it somewhere safe. It resets a forgotten password.
echo   This is not a wallet seed phrase. Never type a seed phrase into this installer.
set "CODE="
set "BACK="
set /p "BACK=  Press Enter once you've written it down: "
exit /b 0
:nocode
echo   ! No recovery code could be made.
exit /b 0

:unlock
set "UNLOCKED=1"
if not exist "%LOCK%" exit /b 0
set "UNLOCKED=0"
set "TRIES=0"
echo   This installer is password protected ^(at "Enter passphrase", type that password^).
:unlocktry
ssh-keygen -y -f "%LOCK%" >nul 2>nul
if "%ERRORLEVEL%"=="0" goto :unlocked
echo   Not accepted.
set /a TRIES+=1
if %TRIES% lss 3 goto :unlocktry
:forgot
echo   ! Wrong password. Forgot it?
echo     1^) Use your recovery code, then set a new password
echo     2^) Start over: clear the server list on this computer, then add your servers again
set "ACT="
set /p "ACT=  Choose 1 or 2 (Enter to close): "
if "%ACT%"=="1" goto :recover
if "%ACT%"=="2" goto :startover
exit /b 0
:recover
if not exist "%RECOVERY%" goto :norecovery
echo   At "Enter passphrase", type your recovery code, with its dashes.
set "TRIES=0"
:recovertry
ssh-keygen -y -f "%RECOVERY%" >nul 2>nul
if "%ERRORLEVEL%"=="0" goto :recovered
set /a TRIES+=1
if %TRIES% lss 3 goto :recovertry
echo   ! Wrong recovery code.
exit /b 0
:recovered
echo   Recovery code accepted.
set "UNLOCKED=1"
call :setpass
exit /b 0
:norecovery
echo   ! No recovery code was made for this password. Open the installer again and choose Start over.
exit /b 0
:startover
echo   Your nodes keep running and your SSH key stays. The server list is set aside, not deleted.
set "SURE="
set /p "SURE=  Type START OVER to confirm: "
if not "%SURE%"=="START OVER" exit /b 0
if exist "%USERPROFILE%\demos-fleet\fleet.conf" ren "%USERPROFILE%\demos-fleet\fleet.conf" "fleet.conf.before-start-over-%RANDOM%%RANDOM%"
del /q "%LOCK%"
if exist "%RECOVERY%" del /q "%RECOVERY%"
echo   Started over. Add each server again with option 5, then set a new password with option 14 if you like.
set "UNLOCKED=1"
exit /b 0
:unlocked
set "UNLOCKED=1"
exit /b 0

:checkone
call :askserver || goto :menu
call :ensurekey
call :asklogin || goto :menu
echo.
echo ==^> Checking %IP% for updates
ssh -t %OPTS% %LOGIN%@%IP% "if command -v demos-update >/dev/null 2>&1; then sudo demos-update --check; else exit 20; fi"
set "RC=%ERRORLEVEL%"
if "%RC%"=="0" goto :upd0
if "%RC%"=="10" goto :upd10
if "%RC%"=="20" goto :upd20
echo   The check didn't finish ^(see the message above^).
goto :menu
:upd0
echo   No tool updates waiting.
goto :menu
:upd10
set "ANS=y"
set /p "ANS=  Install the tool updates now? The node keeps running. [Y/n]: "
if /i "%ANS:~0,1%"=="n" goto :menu
ssh -t %OPTS% %LOGIN%@%IP% "sudo demos-update"
goto :menu
:upd20
echo   ! This server doesn't have demos-update yet ^(it was set up before tool updates existed^).
set "ANS=y"
set /p "ANS=  Install it now? It brings the latest tools and keeps them up to date automatically. [Y/n]: "
if /i "%ANS:~0,1%"=="n" goto :menu
ssh -t %OPTS% %LOGIN%@%IP% "curl -fsSL %RAW%/demos-update | sudo bash -s -- --install"
goto :menu

rem ============================================================= 3. reconnect to a setup
:reconnect
call :askserver || goto :menu
call :ensurekey
call :asklogin || goto :menu
ssh -t %OPTS% %LOGIN%@%IP% "tmux has-session -t demos-setup 2>/dev/null && exec tmux attach -t demos-setup; if [ $(id -u) != 0 ]; then sudo tmux has-session -t demos-setup 2>/dev/null && exec sudo tmux attach -t demos-setup; fi; echo '  No setup is running on this server.'"
goto :menu

rem ===================================================== 4 and 6. Telegram alerts, security
:telegram
set "ADDON=telegram"
goto :addon
:addon
if not defined LOCAL goto :addon2
echo   This option needs the GitHub repository ^(this copy runs in --local mode^).
goto :menu
:addon2
call :askserver || goto :menu
call :ensurekey
call :asklogin || goto :menu
echo.
echo ==^> Getting the helper on the VPS
set "FETCHFILE=demos-addons"
call :remotefetch || goto :addonfail
ssh -t %OPTS% %LOGIN%@%IP% "sudo bash ~/demos-addons %ADDON%"
rem linked nodes watch each other: no menu item needed for it
if "%ADDON%"=="telegram" call :linkfleet
goto :menu
:addonfail
echo   The download on the VPS failed ^(see the message above^).
goto :menu

rem ====================================================================== 5. add a VPS to the fleet
:dashboard
if not defined LOCAL goto :dash2
echo   This option needs the GitHub repository ^(this copy runs in --local mode^).
goto :menu
:dash2
set "FDIR=%USERPROFILE%\demos-fleet"
if exist "%FDIR%\fleet.conf" goto :dash3
echo   ! There are no nodes in your fleet yet: add them first ^(option 5^).
goto :menu
:dash3
set "PY="
py -3 -c "import sys; sys.exit(sys.version_info < (3, 8))" >nul 2>nul && set "PY=py -3"
if not defined PY python -c "import sys; sys.exit(sys.version_info < (3, 8))" >nul 2>nul && set "PY=python"
if defined PY goto :dash4
echo   ! The dashboard needs Python 3.8 or newer: get it from https://www.python.org/downloads/
echo     In its installer, tick "Add python.exe to PATH", then open the launcher again.
goto :menu
:dash4
call :fetchlocal demos-fleet.py "%FDIR%\demos-fleet.py" || goto :dashfail
rem without a window, behind an icon by the clock; pythonw is Python with no console
set "PYW=pythonw"
if "%PY%"=="py -3" set "PYW=pyw -3"
%PYW% -c "" >nul 2>nul || goto :dashwindow
start "" %PYW% "%FDIR%\demos-fleet.py" web --tray
echo.
echo   The dashboard is opening in your browser: http://127.0.0.1:8080/
echo   It runs behind an icon by the clock ^(maybe under the ^^ arrow^), so this menu stays usable.
echo   Double-click the icon to open the page again; right-click it to stop.
goto :menu
:dashwindow
start "Demos node dashboard - close this window to stop it" /min %PY% "%FDIR%\demos-fleet.py" web
echo.
echo   The dashboard is opening in your browser. To stop it, close its minimized window.
goto :menu
:dashfail
echo   ! Couldn't download the dashboard from GitHub.
goto :menu

:addfleet
if not defined LOCAL goto :addfleet2
echo   This option needs the GitHub repository ^(this copy runs in --local mode^).
goto :menu
:addfleet2
set "FDIR=%USERPROFILE%\demos-fleet"
set "FCONF=%USERPROFILE%\demos-fleet\fleet.conf"
if not exist "%FDIR%" mkdir "%FDIR%"
echo.
echo ==^> Your fleet: %FCONF%
if exist "%FCONF%" goto :fleethave
:fleetfirstuser
set "DEFUSER=demos"
set /p "DEFUSER=  Node user on your VPSs, a login name and not an IP address [demos]: "
echo %DEFUSER%| findstr /r "^[a-z_][a-z0-9_-]*$" >nul || goto :fleetfirstuser
> "%FCONF%" echo # demos-fleet settings. Keep this file private (it can hold your Telegram token).
>>"%FCONF%" echo # [fleet] = settings shared by all nodes. Each [name] section below is one node;
>>"%FCONF%" echo # a node section can override any shared setting (for example ssh_port).
>>"%FCONF%" echo.
>>"%FCONF%" echo [fleet]
>>"%FCONF%" echo node_user = %DEFUSER%
>>"%FCONF%" echo ssh_port = 22
>>"%FCONF%" echo branch =
>>"%FCONF%" echo commit =
>>"%FCONF%" echo open_omni = yes
>>"%FCONF%" echo node_port = 54550
>>"%FCONF%" echo copy_root_key = yes
>>"%FCONF%" echo harden_ssh = yes
>>"%FCONF%" echo telegram_bot_token =
>>"%FCONF%" echo telegram_chat_id =
>>"%FCONF%" echo ssh_key =
>>"%FCONF%" echo deploy_user = root
>>"%FCONF%" echo deploy_port = 22
echo   Created %FCONF%
:fleethave
set "DEFUSER="
for /f "usebackq tokens=1,* delims==" %%a in ("%FCONF%") do call :fleetdef "%%a" "%%b"
if not defined DEFUSER set "DEFUSER=demos"
rem an IP address typed as the node user would break every node that relies on the default
echo %DEFUSER%| findstr /r "^[0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*$" >nul || goto :fleetuserok
echo   ! The node user saved in your fleet is an IP address ^(%DEFUSER%^). It should be a login name.
:fleetuserask
set "NEWUSER=demos"
set /p "NEWUSER=  Node user on your VPSs [demos]: "
echo %NEWUSER%| findstr /r "^[a-z_][a-z0-9_-]*$" >nul || goto :fleetuserask
powershell -NoProfile -Command "$re='^(node_user\s*=\s*)'+[regex]::Escape($env:DEFUSER)+'\s*$'; $o=(Get-Content -LiteralPath $env:FCONF) -replace $re,('${1}'+$env:NEWUSER); Set-Content -LiteralPath $env:FCONF -Value $o"
set "DEFUSER=%NEWUSER%"
:fleetuserok
set "FNAME="
set /p "FNAME=  Name for this node (for example demos-04): "
if "%FNAME%"=="" goto :menu
echo %FNAME%| findstr /r "^[A-Za-z0-9][A-Za-z0-9_-]*$" >nul || goto :badfname
set "REPLACE="
findstr /l /x /c:"[%FNAME%]" "%FCONF%" >nul || goto :fleetnew
set "ANS=n"
set /p "ANS=  %FNAME% is already in your fleet. Enter its details again? [y/N]: "
if /i not "%ANS:~0,1%"=="y" goto :menu
set "REPLACE=yes"
:fleetnew
call :askserver || goto :menu
call :ensurekey
set "FUSER=%DEFUSER%"
set /p "FUSER=  Its node user [%DEFUSER%]: "
set "FMAIN=n"
set /p "FMAIN=  Is it a beta mainnet node (port 54550)? [y/N]: "
rem drop the old entry, only now that the new details are in
if defined REPLACE powershell -NoProfile -Command "$s=$false; $o=Get-Content -LiteralPath $env:FCONF | ForEach-Object { if($_ -match '^\['){$s=($_.Trim() -ceq ('['+$env:FNAME+']'))}; if(-not $s){$_} }; Set-Content -LiteralPath $env:FCONF -Value $o"
>>"%FCONF%" echo.
>>"%FCONF%" echo [%FNAME%]
>>"%FCONF%" echo ip = %IP%
if /i not "%FUSER%"=="%DEFUSER%" >>"%FCONF%" echo node_user = %FUSER%
if not "%PORT%"=="22" >>"%FCONF%" echo ssh_port = %PORT%
if /i "%FMAIN:~0,1%"=="y" >>"%FCONF%" echo node_port = 54550
echo   Added %FNAME% ^(%IP%^) to %FCONF%
call :fetchlocal demos-fleet.py "%FDIR%\demos-fleet.py" && echo   demos-fleet.py is in %FDIR%
ssh %OPTS% -o BatchMode=yes %FUSER%@%IP% true >nul 2>nul && goto :fleetkeyok
echo   ! Your key doesn't log in as %FUSER%@%IP% yet.
echo   For a new server, set it up first ^(option 1^). For one that's already set up, save your key now.
set "ANS=n"
set /p "ANS=  Save your key there, with %FUSER%'s password? [y/N]: "
if /i not "%ANS:~0,1%"=="y" goto :fleetkeydone
echo   ! Careful: 3 wrong passwords in 10 minutes can block your IP for an hour.
type "%KEY%.pub" | ssh %OPTS% %FUSER%@%IP% "mkdir -p ~/.ssh && chmod 700 ~/.ssh && cat >> ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys"
ssh %OPTS% -o BatchMode=yes %FUSER%@%IP% true >nul 2>nul && goto :fleetkeyok
echo   ! It still doesn't log in. Check the IP, port, user and password, then add %FNAME% again ^(option 5^).
goto :fleetkeydone
:fleetkeyok
echo   Your key logs in as %FUSER%@%IP%
:fleetkeydone
call :linkfleet
echo.
echo   The launcher updates every node in this file when you publish a new version.
echo   The fleet tool ^(needs Python 3^) works from that folder too, for example:
echo       cd /d "%FDIR%" ^&^& py demos-fleet.py status
goto :menu
:badfname
echo   Use letters, digits, - or _ for the name.
goto :menu

rem ===================================================================== 6. link my nodes
rem Each node's health monitor compares its block height with the others (REFERENCE_URLS in
rem ~/.demos-monitor.env, which belongs to the node user: no sudo needed).
:linkfleet
set "FCONF=%USERPROFILE%\demos-fleet\fleet.conf"
if not exist "%FCONF%" exit /b 0
set "LISTFILE=%TEMP%\demos-fleet-nodes.txt"
type nul > "%LISTFILE%"
set "FLEETACTION=fleetlist"
call :fleetparse
set "FLEETACTION="
set "NCOUNT=0"
for /f "usebackq" %%a in ("%LISTFILE%") do set /a NCOUNT+=1
if %NCOUNT% LSS 2 exit /b 0
echo.
echo ==^> Linking your fleet nodes to each other
set "NOTLINKED="
set "NOALERT="
for /f "usebackq tokens=1-5" %%a in ("%LISTFILE%") do call :linkone %%a %%b %%c %%d %%e
if defined NOTLINKED echo   Not linked:%NOTLINKED%
if defined NOALERT echo   No Telegram monitoring yet on:%NOALERT% ^(set it up with option 4 to include them^).
exit /b 0

:fleetlist
>>"%LISTFILE%" echo %~1 %~2 %~3 %~4 %~5
exit /b 0

:linkone
rem %1 name  %2 ip  %3 user  %4 ssh port  %5 node port: point this node at all the others
set "URLS="
for /f "usebackq tokens=1-5" %%a in ("%LISTFILE%") do if not "%%a"=="%~1" call :addurl %%b %%e
ssh -n -p %~4 -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new %~3@%~2 "U=%URLS%; set -f; F=$HOME/.demos-monitor.env; [ -f $F ] || exit 20; if grep -q ^REFERENCE_URLS= $F; then sed -i s#^REFERENCE_URLS=.*#REFERENCE_URLS=$U# $F; else echo REFERENCE_URLS=$U >> $F; fi"
set "RC=%ERRORLEVEL%"
if "%RC%"=="0" echo   %~1 now watches: %URLS%
if "%RC%"=="0" exit /b 0
if "%RC%"=="20" set "NOALERT=%NOALERT% %~1"
if "%RC%"=="20" exit /b 0
if "%RC%"=="255" echo   ! %~1 ^(%~2^): couldn't log in as %~3.
if not "%RC%"=="255" echo   ! %~1: couldn't change its settings.
set "NOTLINKED=%NOTLINKED% %~1"
exit /b 0

:addurl
if defined URLS set "URLS=%URLS%,http://%~1:%~2"
if not defined URLS set "URLS=http://%~1:%~2"
exit /b 0

rem ========================================================================= 7. beta mainnet
:stake
set "ADDON=stake"
goto :gate
:mainnet
set "ADDON=mainnet"
:gate
if "%MAINNET_OPEN%"=="yes" goto :addon
echo   Coming soon: beta mainnet isn't open to other validators yet. The Demos team will announce when it is.
set "ANS=n"
set /p "ANS=  Has the Demos team told you that your node can join now? [y/N]: "
if /i "%ANS:~0,1%"=="y" goto :addon
goto :menu

rem ================================================================= 11. back up your keys
:backupkeys
if not defined LOCAL goto :backup2
echo   This option needs the GitHub repository ^(this copy runs in --local mode^).
goto :menu
:backup2
call :askserver || goto :menu
call :ensurekey
call :asklogin || goto :menu
echo.
echo ==^> Getting the helper on the VPS
set "FETCHFILE=demos-addons"
call :remotefetch || goto :addonfail
ssh -t %OPTS% %LOGIN%@%IP% "sudo bash ~/demos-addons backup" || goto :backupnone
for /f %%t in ('powershell -NoProfile -Command "Get-Date -Format yyyyMMdd-HHmmss"') do set "STAMP=%%t"
set "BDIR=%USERPROFILE%\demos-backups\%IP%-%STAMP%"
mkdir "%BDIR%\ssh"
scp -P %PORT% -o StrictHostKeyChecking=accept-new -q %LOGIN%@%IP%:demos-key-backup.enc "%BDIR%\node-keys.tar.gz.enc" || goto :backupnocopy
echo   Node key backup ^(encrypted^) copied
scp -P %PORT% -o StrictHostKeyChecking=accept-new -q %LOGIN%@%IP%:demos-key-backup.txt "%BDIR%\README.txt" && echo   Restore instructions copied ^(README.txt^) || echo   ! Couldn't copy the restore instructions.
ssh %OPTS% %LOGIN%@%IP% "rm -f ~/demos-key-backup.enc ~/demos-key-backup.txt"
if exist "%USERPROFILE%\demos-fleet\fleet.conf" copy /y "%USERPROFILE%\demos-fleet\fleet.conf" "%BDIR%\fleet.conf" >nul && echo   Your fleet list copied || echo   ! Your fleet list was NOT copied.
copy /y "%KEY%" "%BDIR%\ssh\id_ed25519" >nul || goto :backupnossh
copy /y "%KEY%.pub" "%BDIR%\ssh\id_ed25519.pub" >nul || goto :backupnossh
echo   Your SSH key copied
ssh-keygen -y -P "" -f "%BDIR%\ssh\id_ed25519" >nul 2>nul || goto :backupdone
set "ANS=y"
set /p "ANS=  Your SSH key has no passphrase. Protect the copy in this backup with one? [Y/n]: "
if /i "%ANS:~0,1%"=="n" goto :backupdone
ssh-keygen -p -f "%BDIR%\ssh\id_ed25519"
goto :backupdone
:backupnossh
echo   ! Your SSH key was NOT copied.
:backupdone
echo.
echo ==^> Backup saved in %BDIR%
goto :menu
:backupnone
echo   No backup was made ^(see the message above^).
goto :menu
:backupnocopy
echo   Couldn't copy the backup to this computer. Run this option again.
goto :menu

rem ================================================================ 12. restore from a backup
:restore
echo     a^) Node identity ^(onto a server^)
echo     s^) SSH key ^(onto this computer^)
echo     b^) Back
set "RW="
set /p "RW=  Restore what? "
if /i "%RW%"=="a" goto :restoreid
if /i "%RW%"=="s" goto :restoressh
goto :menu

:restoreid
if not defined LOCAL goto :restoreid2
echo   This option needs the GitHub repository ^(this copy runs in --local mode^).
goto :menu
:restoreid2
call :pickbackup || goto :menu
if not exist "%BDIR%\node-keys.tar.gz.enc" goto :restorenokeys
echo   Now the server to put the node key on:
call :askserver || goto :menu
call :ensurekey
call :asklogin || goto :menu
echo.
echo ==^> Getting the helper on the VPS
set "FETCHFILE=demos-addons"
call :remotefetch || goto :addonfail
scp -P %PORT% -o StrictHostKeyChecking=accept-new -q "%BDIR%\node-keys.tar.gz.enc" %LOGIN%@%IP%:demos-restore.enc || goto :restorenocopy
ssh -t %OPTS% %LOGIN%@%IP% "sudo bash ~/demos-addons restore" || echo   ! The restore stopped early ^(see the message above^).
ssh %OPTS% %LOGIN%@%IP% "rm -f ~/demos-restore.enc"
goto :menu
:restorenokeys
echo   That folder has no node-keys.tar.gz.enc.
goto :menu
:restorenocopy
echo   Couldn't copy the backup to the server.
goto :menu

:restoressh
call :pickbackup || goto :menu
if not exist "%BDIR%\ssh\id_ed25519" goto :restorenossh
if not exist "%BDIR%\ssh\id_ed25519.pub" goto :restorenossh
if not exist "%USERPROFILE%\.ssh" mkdir "%USERPROFILE%\.ssh"
if not exist "%KEY%.pub" if not exist "%KEY%" goto :restorecopy
set "HAVE="
set "WANT="
if exist "%KEY%.pub" for /f "usebackq tokens=2" %%k in ("%KEY%.pub") do set "HAVE=%%k"
for /f "usebackq tokens=2" %%k in ("%BDIR%\ssh\id_ed25519.pub") do set "WANT=%%k"
if not "%HAVE%"=="%WANT%" goto :restorediffers
if exist "%KEY%" goto :restoresame
goto :restorecopy
:restorediffers
echo   ! This computer already has a different SSH key. Servers that only know it would stop accepting you.
set "ANS=n"
set /p "ANS=  Replace it with the one from the backup? The current one is kept under another name. [y/N]: "
if /i not "%ANS:~0,1%"=="y" goto :restorekept
for /f %%t in ('powershell -NoProfile -Command "Get-Date -Format yyyyMMdd-HHmmss"') do set "STAMP=%%t"
if exist "%KEY%" move "%KEY%" "%KEY%.before-restore-%STAMP%" >nul
if exist "%KEY%.pub" move "%KEY%.pub" "%KEY%.before-restore-%STAMP%.pub" >nul
echo   Current key kept as %KEY%.before-restore-%STAMP%
:restorecopy
copy /y "%BDIR%\ssh\id_ed25519" "%KEY%" >nul || goto :restorefail
copy /y "%BDIR%\ssh\id_ed25519.pub" "%KEY%.pub" >nul || goto :restorefail
echo   SSH key restored to %KEY%
ssh-keygen -y -P "" -f "%KEY%" >nul 2>nul && goto :restorefleet
echo   It has a passphrase. The launcher logs in without asking for one, so it needs the key without it.
set "ANS=y"
set /p "ANS=  Remove the passphrase from the restored key? [Y/n]: "
if /i "%ANS:~0,1%"=="n" goto :restorefleet
ssh-keygen -p -N "" -f "%KEY%"
goto :restorefleet
:restoresame
echo   This computer already has that SSH key.
goto :restorefleet
:restorekept
echo   Your SSH key was left as it is.
:restorefleet
set "FCONF=%USERPROFILE%\demos-fleet\fleet.conf"
if not exist "%BDIR%\fleet.conf" goto :menu
if not exist "%FCONF%" goto :restorefleetnew
fc /b "%FCONF%" "%BDIR%\fleet.conf" >nul 2>nul && goto :menu
set "ANS=n"
set /p "ANS=  Replace your fleet list with the one from the backup? [y/N]: "
if /i not "%ANS:~0,1%"=="y" goto :menu
copy /y "%FCONF%" "%FCONF%.before-restore" >nul
goto :restorefleetcopy
:restorefleetnew
set "ANS=y"
set /p "ANS=  Restore your fleet list too? [Y/n]: "
if /i "%ANS:~0,1%"=="n" goto :menu
if not exist "%USERPROFILE%\demos-fleet" mkdir "%USERPROFILE%\demos-fleet"
:restorefleetcopy
copy /y "%BDIR%\fleet.conf" "%FCONF%" >nul && echo   Fleet list restored
goto :menu
:restorenossh
echo   That backup has no SSH key.
goto :menu
:restorefail
echo   ! Couldn't copy the SSH key.
goto :menu

:pickbackup
rem Sets BDIR to a folder made by option 10
set "BROOT=%USERPROFILE%\demos-backups"
set "NEWEST="
if not exist "%BROOT%" goto :pickask
echo   Your backups in %BROOT% ^(newest first^):
for /f "delims=" %%d in ('dir /b /ad /o-d "%BROOT%" 2^>nul') do (
  echo     %%d
  if not defined NEWEST set "NEWEST=%%d"
)
:pickask
set "BNAME=%NEWEST%"
if defined NEWEST echo   Press Enter for the newest: %NEWEST%
set /p "BNAME=  Which one? Type its name, or the full path of a backup folder: "
if not defined BNAME goto :picknone
set "BNAME=%BNAME:"=%"
if exist "%BROOT%\%BNAME%\" set "BDIR=%BROOT%\%BNAME%" & exit /b 0
if exist "%BNAME%\" set "BDIR=%BNAME%" & exit /b 0
echo   No folder called that.
exit /b 1
:picknone
echo   There's no backup to restore from. Make one with option 10.
exit /b 1

rem ========================================================================= subroutines
:fleetparse
rem Reads fleet.conf: [fleet] defaults, then one [name] section per node
set "FDU=user"
set "FDP=22"
set "FDNP=54550"
set "SEC="
set "NIP="
set "NUSR="
set "NPRT="
set "NNP="
if not defined FLEETACTION set "FLEETACTION=fleetcheck1"
for /f "usebackq delims=" %%L in ("%FCONF%") do call :fleetline "%%L"
call :fleetemit
exit /b 0

:fleetline
set "LN=%~1"
if "%LN:~0,1%"=="#" exit /b 0
if "%LN:~0,1%"=="[" goto :fleetsection
for /f "tokens=1,* delims==" %%a in ("%LN%") do call :fleetkv "%%a" "%%b"
exit /b 0
:fleetsection
call :fleetemit
set "SEC=%LN:~1,-1%"
set "NIP="
set "NUSR="
set "NPRT="
set "NNP="
exit /b 0

:fleetkv
set "K=%~1"
set "V=%~2"
if defined K set "K=%K: =%"
if defined V set "V=%V: =%"
if not "%SEC%"=="fleet" goto :fleetkvnode
if "%K%"=="node_user" set "FDU=%V%"
if "%K%"=="ssh_port" set "FDP=%V%"
if "%K%"=="node_port" if defined V set "FDNP=%V%"
exit /b 0
:fleetkvnode
if "%K%"=="ip" set "NIP=%V%"
if "%K%"=="node_user" set "NUSR=%V%"
if "%K%"=="ssh_port" set "NPRT=%V%"
if "%K%"=="node_port" set "NNP=%V%"
exit /b 0

:fleetemit
if "%SEC%"=="" exit /b 0
if "%SEC%"=="fleet" exit /b 0
if "%NIP%"=="" exit /b 0
set "EU=%NUSR%"
if "%EU%"=="" set "EU=%FDU%"
set "EP=%NPRT%"
if "%EP%"=="" set "EP=%FDP%"
set "ENP=%NNP%"
if "%ENP%"=="" set "ENP=%FDNP%"
call :%FLEETACTION% "%SEC%" "%NIP%" "%EU%" "%EP%" "%ENP%"
exit /b 0

:fleetcheck1
echo.
echo   %~1 ^(%~2^)
ssh -n -p %~4 -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new %~3@%~2 "U=/usr/local/sbin/demos-update; [ -x $U ] || exit 20; sudo -n $U --check"
set "RC=%ERRORLEVEL%"
if "%RC%"=="0" exit /b 0
if "%RC%"=="10" >>"%WAITFILE%" echo %~1 %~2 %~3 %~4
if "%RC%"=="10" exit /b 0
if "%RC%"=="20" echo   ! No demos-update on this node yet: check it with 'One node' to install it.
if "%RC%"=="255" echo   ! Couldn't log in as %~3 ^(offline, wrong user or port, or your IP is blocked^).
if not "%RC%"=="20" if not "%RC%"=="255" echo   ! Couldn't check without a password yet ^(it stops asking after the node's next automatic check^).
set "NOTCHK=%NOTCHK% %~1"
exit /b 0

:fleetupdate
rem Once per new release: update the helper tools on the fleet nodes that have automatic updates on
set "FCONF=%USERPROFILE%\demos-fleet\fleet.conf"
if not exist "%FCONF%" exit /b 0
curl -fsSL --max-time 10 -o "%TEMP%\demos-sums.txt" %RAW%/SHA256SUMS >nul 2>nul || exit /b 0
set "SERIAL="
for /f "tokens=3" %%s in ('findstr /b /c:"# serial " "%TEMP%\demos-sums.txt"') do set "SERIAL=%%s"
if not defined SERIAL exit /b 0
rem its own name: demos-install.sh keeps a FILE called .rollout here
set "MARKS=%USERPROFILE%\demos-fleet\.rollout-win"
if not exist "%MARKS%\" mkdir "%MARKS%"
set "LISTFILE=%TEMP%\demos-fleet-nodes.txt"
type nul > "%LISTFILE%"
set "FLEETACTION=fleetlist"
call :fleetparse
set "FLEETACTION="
for /f "usebackq tokens=1-4" %%a in ("%LISTFILE%") do call :updateone %%a %%b %%c %%d
exit /b 0

:updateone
set "LAST="
if exist "%MARKS%\%1" set /p "LAST=" < "%MARKS%\%1"
if "%LAST%"=="%SERIAL%" exit /b 0
echo   New version: updating %1 ^(%2^) ...
ssh -n -p %4 -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new %3@%2 "U=/usr/local/sbin/demos-update; [ -x $U ] || exit 20; systemctl is-enabled --quiet demos-update.timer || exit 21; if [ $(id -u) = 0 ]; then $U --quiet; else sudo -n $U --quiet; fi" >nul 2>nul
set "RC=%ERRORLEVEL%"
if "%RC%"=="0" goto :updated
if "%RC%"=="21" goto :updateoff
if "%RC%"=="20" echo   ! %1: has no updater yet. Choose 2, then one node, once.
if "%RC%"=="255" echo   ! %1: couldn't log in ^(offline, wrong user or port, or your IP is blocked^).
if not "%RC%"=="20" if not "%RC%"=="255" echo   ! %1: the update didn't finish. Check it with option 2.
exit /b 0
:updated
echo   %1: up to date
> "%MARKS%\%1" echo %SERIAL%
exit /b 0
:updateoff
echo   %1: automatic updates are off, so it was left as it is. Option 2 updates it.
> "%MARKS%\%1" echo %SERIAL%
exit /b 0

:readycheck
rem Says which fleet nodes have finished syncing on beta mainnet and aren't validating yet
set "FCONF=%USERPROFILE%\demos-fleet\fleet.conf"
if not exist "%FCONF%" exit /b 0
set "LISTFILE=%TEMP%\demos-fleet-nodes.txt"
type nul > "%LISTFILE%"
set "FLEETACTION=fleetlist"
call :fleetparse
set "FLEETACTION="
set "READY="
set "DOWN="
for /f "usebackq tokens=1-4" %%a in ("%LISTFILE%") do call :readyone %%a %%b %%c %%d
if not defined DOWN goto readyshow
echo.
echo   *** Beta mainnet node is DOWN:%DOWN% ***
echo   Log in to it and run:  ~/start-mainnet.sh -d
powershell -NoProfile -Command "Add-Type -AssemblyName PresentationFramework; [void][System.Windows.MessageBox]::Show('Beta mainnet node is DOWN: ' + $env:DOWN.Trim(), 'Demos Node Launcher')" >nul 2>nul
:readyshow
if not defined READY exit /b 0
echo.
echo   *** Ready to stake on node:%READY% ***
echo   To take a seat: choose 7 and pick that server.
powershell -NoProfile -Command "Add-Type -AssemblyName PresentationFramework; [void][System.Windows.MessageBox]::Show('Ready to stake on node: ' + $env:READY.Trim(), 'Demos Node Launcher')" >nul 2>nul
exit /b 0

:readyone
for /f "delims=" %%r in ('ssh -n -p %4 -o BatchMode^=yes -o ConnectTimeout^=8 -o StrictHostKeyChecking^=accept-new %3@%2 "demos-mainnet status --brief" 2^>nul') do (
  if "%%r"=="READY" call set "READY=%%READY%% %1"
  if "%%r"=="DOWN" call set "DOWN=%%DOWN%% %1"
)
exit /b 0

:fleetinstall
ssh -n -p %4 -o BatchMode=yes -o ConnectTimeout=10 %3@%2 "sudo -n /usr/local/sbin/demos-update --quiet" >nul 2>nul && echo   %1: updated
if errorlevel 1 echo   ! %1: the update didn't finish. Check it with 'One node'.
exit /b 0

:security
if not defined LOCAL goto :security2
echo   This option needs the GitHub repository ^(this copy runs in --local mode^).
goto :menu
:security2
call :ensurekey
set "FCONF=%USERPROFILE%\demos-fleet\fleet.conf"
if not exist "%FCONF%" goto :secother_once
:seclist
set "LISTFILE=%TEMP%\demos-fleet-nodes.txt"
type nul > "%LISTFILE%"
set "FLEETACTION=fleetlist"
call :fleetparse
set "FLEETACTION="
set "NCOUNT=0"
for /f "usebackq" %%a in ("%LISTFILE%") do set /a NCOUNT+=1
if %NCOUNT%==0 goto :secother_once
echo.
echo   Which server?
set "N=0"
for /f "usebackq tokens=1-2" %%a in ("%LISTFILE%") do call :secshow %%a %%b
echo     o^) Another server, by its IP
echo     b^) Back
set "PICK="
set /p "PICK=  Choose: "
if not defined PICK goto :menu
if /i "%PICK%"=="b" goto :menu
if /i "%PICK%"=="o" goto :secother
set "N=0"
set "SNAME="
for /f "usebackq tokens=1-4" %%a in ("%LISTFILE%") do call :secpick %%a %%b %%c %%d
if not defined SNAME echo   Type a number from the list, o, or b.
if not defined SNAME goto :seclist
set "OPTS=-p %PORT% -o StrictHostKeyChecking=accept-new -o ConnectTimeout=15"
ssh %OPTS% -o BatchMode=yes %LOGIN%@%IP% true >nul 2>nul || goto :secnologin
call :secsession
goto :seclist
:secnologin
echo   ! Your key doesn't log in to %SNAME% ^(%IP%^) as %LOGIN% ^(no key saved there, offline, wrong user or port, or your IP is blocked^).
set "ANS=n"
set /p "ANS=  Open its menu with %LOGIN%'s password instead? It asks more than once; item 9 then saves your key. [y/N]: "
if /i "%ANS:~0,1%"=="y" call :secsession
goto :seclist
:secother
call :askserver || goto :seclist
call :asklogin || goto :seclist
call :secsession
goto :seclist
:secother_once
call :askserver || goto :menu
call :asklogin || goto :menu
call :secsession
goto :menu

:secshow
set /a N+=1
echo     %N%^) %1 ^(%2^)
exit /b 0

:secpick
set /a N+=1
if not "%N%"=="%PICK%" exit /b 0
set "SNAME=%1"
set "IP=%2"
set "LOGIN=%3"
set "PORT=%4"
exit /b 0

:secsession
echo.
echo ==^> Getting the security menu on %IP%
set "FETCHFILE=demos-addons"
call :remotefetch || goto :secfail
if /i not "%LOGIN%"=="root" echo   The server asks for the password of %LOGIN% ^(your node user, not root^).
rem your PUBLIC key goes along, for the menu's "direct login" item
set "PUBKEY="
for /f "usebackq tokens=1,2" %%a in ("%KEY%.pub") do set "PUBKEY=%%a %%b"
ssh -t %OPTS% %LOGIN%@%IP% "sudo bash ~/demos-addons harden --key '%PUBKEY%'"
exit /b 0
:secfail
echo   The download on the VPS failed ^(see the message above^).
exit /b 0

:asklogin
rem Options 2-4: log in as root or the node user; adds your key with a password if needed
echo   Servers set up with the Demos setup script don't allow root: use your node user there.
set "LOGIN=root"
set /p "LOGIN=  Log in as [root]: "
ssh %OPTS% -o BatchMode=yes %LOGIN%@%IP% true >nul 2>nul && goto :loginok
echo   ! Your key doesn't log in as %LOGIN% yet. Enter %LOGIN%'s password once to add it ^(nothing shows^).
echo   ! Careful: 3 wrong passwords in 10 minutes can block your IP for an hour.
type "%KEY%.pub" | ssh %OPTS% %LOGIN%@%IP% "mkdir -p ~/.ssh && chmod 700 ~/.ssh && cat >> ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys"
ssh %OPTS% -o BatchMode=yes %LOGIN%@%IP% true >nul 2>nul && goto :loginok
echo   Couldn't log in as %LOGIN%. Check the IP, port, user and password.
echo   A connection that times out can mean the server blocked your IP for an hour after failed logins.
exit /b 1
:loginok
echo   Logged in as %LOGIN%
if /i not "%LOGIN%"=="root" echo   The server may ask for the password of %LOGIN% ^(your node user, not root^).
exit /b 0

:remotefetch
rem The VPS downloads FETCHFILE from GitHub to ~/FETCHFILE and checks the signature and checksum itself.
rem Same commands as in demos-install.sh.
ssh %OPTS% %LOGIN%@%IP% "R=%TOOLS_REPO%; B=%TOOLS_BRANCH%; S='%TOOLS_SIGNER%'; F=%FETCHFILE%; set -e; command -v curl >/dev/null || apt-get -o DPkg::Lock::Timeout=600 install -y curl >/dev/null; T=$(mktemp -d); cd $T; C=$(curl -fsS --max-time 20 -H 'Accept: application/vnd.github.sha' https://api.github.com/repos/$R/commits/$B 2>/dev/null || true); [[ $C =~ ^[0-9a-f]{40}$ ]] || C=$B; U=https://raw.githubusercontent.com/$R/$C; curl -fsSL --retry 3 -o s.sh $U/$F; curl -fsSL --retry 3 -o SUMS $U/SHA256SUMS; [[ -n $S ]] || { echo '  No signing key is set in this installer. Nothing was run.'; exit 1; }; curl -fsSL --retry 3 -o SUMS.sig $U/SHA256SUMS.sig; echo demos-tools $S > as; ssh-keygen -Y verify -f as -I demos-tools -n demos-tools -s SUMS.sig < SUMS >/dev/null 2>&1 || { echo '  SIGNATURE CHECK FAILED: the files on GitHub were not signed by the expected key. Nothing was run.'; exit 1; }; echo '  Signature checked'; H=$(awk -v f=$F '$2==f{print $1; exit}' SUMS); [[ -n $H && $(sha256sum s.sh | cut -c1-64) == $H ]] || { echo '  CHECKSUM FAILED. Nothing was run.'; exit 1; }; bash -n s.sh; install -m 700 s.sh $HOME/$F; echo '  Downloaded version '${C:0:12}' to '$HOME/$F; cd /; rm -rf $T"
exit /b %ERRORLEVEL%

:fetchlocal
rem Download %1 from GitHub to %2 on this computer, checked against the signature
set "FL=%TEMP%\demos-fetch"
if not exist "%FL%" mkdir "%FL%"
rem all three from one commit: just after an update, the branch address can serve old and new mixed
set "REF="
for /f "delims=" %%c in ('curl -fsS --max-time 15 -H "Accept: application/vnd.github.sha" https://api.github.com/repos/%TOOLS_REPO%/commits/%TOOLS_BRANCH% 2^>nul') do set "REF=%%c"
if not defined REF set "REF=%TOOLS_BRANCH%"
set "FRAW=https://raw.githubusercontent.com/%TOOLS_REPO%/%REF%"
curl -fsSL --retry 3 -o "%FL%\SHA256SUMS" %FRAW%/SHA256SUMS || exit /b 1
curl -fsSL --retry 3 -o "%FL%\SHA256SUMS.sig" %FRAW%/SHA256SUMS.sig || exit /b 1
curl -fsSL --retry 3 -o "%FL%\%~1" %FRAW%/%~1 || exit /b 1
<nul set /p "=demos-tools %TOOLS_SIGNER%" > "%FL%\allowed"
ssh-keygen -Y verify -f "%FL%\allowed" -I demos-tools -n demos-tools -s "%FL%\SHA256SUMS.sig" < "%FL%\SHA256SUMS" >nul 2>nul || goto :fetchbad
set "WANT="
rem not "findstr /e": it finds no line ends in a file with Unix line endings, like SHA256SUMS
for /f "usebackq tokens=1,2" %%a in ("%FL%\SHA256SUMS") do if "%%b"=="%~1" set "WANT=%%a"
set "HAVE="
for /f "usebackq skip=1 delims=" %%h in (`certutil -hashfile "%FL%\%~1" SHA256`) do if not defined HAVE set "HAVE=%%h"
if not defined WANT goto :fetchbad
if not defined HAVE goto :fetchbad
set "HAVE=%HAVE: =%"
if /i not "%WANT%"=="%HAVE%" goto :fetchbad
copy /y "%FL%\%~1" "%~2" >nul
exit /b 0
:fetchbad
echo   ! The signature or checksum of %~1 didn't match, so it wasn't saved.
exit /b 1

:fleetdef
rem Reads node_user from the [fleet] section (the first node_user line in the file)
if defined DEFUSER exit /b 0
set "FK=%~1"
set "FV=%~2"
set "FK=%FK: =%"
if /i not "%FK%"=="node_user" exit /b 0
for /f "tokens=* delims= " %%v in ("%FV%") do set "DEFUSER=%%v"
exit /b 0


:askserver
set "IP="
set /p "IP=  VPS IP address: "
if "%IP%"=="" exit /b 1
echo %IP%| findstr /r "^[0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*$" >nul || goto :badip
set "PORT=22"
set /p "PORT=  SSH port [22]: "
set "OPTS=-p %PORT% -o StrictHostKeyChecking=accept-new -o ConnectTimeout=15"
exit /b 0
:badip
echo   That doesn't look like an IP address ^(example: 123.45.67.89^).
exit /b 1

:forget
ssh-keygen -R %IP% >nul 2>nul
ssh-keygen -R [%IP%]:%PORT% >nul 2>nul
echo   Old saved key for %IP% removed
exit /b 0

:ensurekey
if exist "%KEY%.pub" goto :keyok
if not exist "%USERPROFILE%\.ssh" mkdir "%USERPROFILE%\.ssh"
ssh-keygen -t ed25519 -N "" -f "%KEY%" -q
echo   Created a new SSH key
exit /b 0
:keyok
echo   Using your SSH key
exit /b 0

:asknodeuser
set "NUSER="
set /p "NUSER=  Its node user (the one you log in with): "
if "%NUSER%"=="" exit /b 1
ssh %OPTS% -o BatchMode=yes %NUSER%@%IP% true >nul 2>nul && goto :nuserok
echo   Couldn't log in as %NUSER%@%IP% with your key. Check the user and SSH port.
echo   A connection that times out can mean the server blocked your IP for an hour after failed logins.
exit /b 1
:nuserok
echo   Logged in as %NUSER%
set "LOGIN=%NUSER%"
exit /b 0

:checkself
rem Started from a downloaded copy? Say so if GitHub has a newer installer.
if defined LOCAL exit /b 0
set "SUMSFILE=%TEMP%\demos-sums.txt"
curl -fsSL --max-time 10 -o "%SUMSFILE%" %RAW%/SHA256SUMS >nul 2>nul || exit /b 0
set "WANT="
for /f "usebackq tokens=1,2" %%a in ("%SUMSFILE%") do if "%%b"=="demos-install.bat" set "WANT=%%a"
set "HAVE="
for /f "usebackq skip=1 delims=" %%h in (`certutil -hashfile "%SELF%" SHA256`) do if not defined HAVE set "HAVE=%%h"
if not defined WANT exit /b 0
if not defined HAVE exit /b 0
set "HAVE=%HAVE: =%"
if /i "%WANT%"=="%HAVE%" exit /b 0
echo   ! A newer installer is available. Open the Demos Network Node Launcher app, or run your install command again.
exit /b 0

:nossh
echo.
echo   The ssh command is missing. Install it: Settings ^> Apps ^> Optional features ^> OpenSSH Client.

:end
echo.
echo   You can close this window now.
