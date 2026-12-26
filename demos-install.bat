@echo off
rem demos-install.bat: run on YOUR Windows computer, not on the VPS.
rem Sets up a fresh VPS as a Demos node in one go. Nothing to download or copy by hand.
rem In Command Prompt:
rem   curl -fsSLo "%TEMP%\demos-install.bat" https://raw.githubusercontent.com/pallytin88/demos-node-tools/main/demos-install.bat && "%TEMP%\demos-install.bat"
rem It sets up your SSH key, has the VPS download the latest setup script from GitHub
rem (checked against its signature), and runs it there in a tmux session.
rem Offline or testing: put demos-node-setup.sh next to this file and run  demos-install.bat --local
setlocal EnableExtensions
if /i "%~1"=="--window" goto :inwindow
start "Demos node installer" cmd /k call "%~f0" --window %*
exit /b
:inwindow
shift
title Demos node installer

rem Filled in by publish.sh
set "TOOLS_REPO=pallytin88/demos-node-tools"
set "TOOLS_BRANCH=main"
set "TOOLS_SIGNER=ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIM08adFbiScqQbu5Z/hOUk9ZGW5GGSDp7/o/QJErNSQi"

set "LOCAL="
if /i "%~1"=="--local" set "LOCAL=1"
if "%TOOLS_REPO:~0,17%"=="YOUR-GITHUB-NAME/" set "LOCAL=1"
if not defined LOCAL goto :haveinput
cd /d "%~dp0"
if exist "demos-node-setup.sh" goto :haveinput
echo.
echo   demos-node-setup.sh is not in this folder: "%~dp0"
echo   Put both files in the same folder and run this again.
goto :end
:haveinput
where ssh >nul 2>nul || (
  echo.
  echo   The ssh command is missing. Install it: Settings ^> Apps ^> Optional features ^> OpenSSH Client.
  goto :end
)

echo.
echo   Demos node installer: sets up your VPS and starts the node setup on it.
if not defined LOCAL echo   The setup script comes straight from github.com/%TOOLS_REPO%.
echo.
set "IP="
set /p "IP=  VPS IP address: "
if "%IP%"=="" goto :end
echo %IP%| findstr /r "^[0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*$" >nul || (
  echo   That doesn't look like an IP address ^(example: 123.45.67.89^).
  goto :end
)
set "PORT=22"
set /p "PORT=  SSH port [22]: "
set "RE=n"
set /p "RE=  Was this IP used by an older server, or did you reinstall it? [y/N]: "
if /i "%RE:~0,1%"=="y" (
  ssh-keygen -R %IP% >nul 2>nul
  ssh-keygen -R [%IP%]:%PORT% >nul 2>nul
  echo   Old saved key for %IP% removed
)
set "KEY=%USERPROFILE%\.ssh\id_ed25519"
set "OPTS=-p %PORT% -o StrictHostKeyChecking=accept-new -o ConnectTimeout=15"

echo.
echo ==^> 1/4  Your SSH key
if exist "%KEY%.pub" (
  echo   Using your existing key
) else (
  if not exist "%USERPROFILE%\.ssh" mkdir "%USERPROFILE%\.ssh"
  ssh-keygen -t ed25519 -N "" -f "%KEY%" -q
  echo   Created a new key
)

echo.
echo ==^> 2/4  Letting your key log in to the VPS
set "LOGIN=root"
set "RUN=bash /root/demos-node-setup.sh"
ssh %OPTS% -o BatchMode=yes root@%IP% true >nul 2>nul && (
  echo   Your key already works for root@%IP%
  goto :check
)
rem A server set up with this script no longer lets root log in: use its node user instead
set "DONE_BEFORE=n"
set /p "DONE_BEFORE=  Was this VPS already set up with the Demos setup script before? [y/N]: "
if /i not "%DONE_BEFORE:~0,1%"=="y" goto :rootpw
set "NUSER="
set /p "NUSER=  Its node user (the one you log in with): "
if "%NUSER%"=="" goto :end
ssh %OPTS% -o BatchMode=yes %NUSER%@%IP% true >nul 2>nul || (
  echo   Couldn't log in as %NUSER%@%IP% with your key. Check the user and SSH port ^(the setup may have changed it^).
  goto :end
)
echo   Logged in as %NUSER% ^(the setup will ask for %NUSER%'s sudo password^)
set "LOGIN=%NUSER%"
set "RUN=sudo bash ~/demos-node-setup.sh"
goto :check

:rootpw
echo   Enter the VPS root password ^(from your provider^). Nothing shows as you type.
type "%KEY%.pub" | ssh %OPTS% root@%IP% "mkdir -p ~/.ssh && chmod 700 ~/.ssh && cat >> ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys"
ssh %OPTS% -o BatchMode=yes root@%IP% true >nul 2>nul || (
  echo   Couldn't log in as root. Check the IP, port and password.
  echo   If this VPS was set up with the Demos script before, root login is off: run this again and answer y to 'already set up'.
  echo   If it says the host key changed, run this again and answer y to the 'older server' question.
  goto :end
)
echo   Key login works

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
ssh %OPTS% %LOGIN%@%IP% "R=%TOOLS_REPO%; B=%TOOLS_BRANCH%; S='%TOOLS_SIGNER%'; set -e; command -v curl >/dev/null || apt-get -o DPkg::Lock::Timeout=600 install -y curl >/dev/null; T=$(mktemp -d); cd $T; C=$(curl -fsS --max-time 20 -H 'Accept: application/vnd.github.sha' https://api.github.com/repos/$R/commits/$B 2>/dev/null || true); [[ $C =~ ^[0-9a-f]{40}$ ]] || C=$B; U=https://raw.githubusercontent.com/$R/$C; curl -fsSL --retry 3 -o s.sh $U/demos-node-setup.sh; curl -fsSL --retry 3 -o SUMS $U/SHA256SUMS; [[ -n $S ]] || { echo '  No signing key is set in this installer. Nothing was run.'; exit 1; }; curl -fsSL --retry 3 -o SUMS.sig $U/SHA256SUMS.sig; echo demos-tools $S > as; ssh-keygen -Y verify -f as -I demos-tools -n demos-tools -s SUMS.sig < SUMS >/dev/null 2>&1 || { echo '  SIGNATURE CHECK FAILED: the files on GitHub were not signed by the expected key. Nothing was run.'; exit 1; }; echo '  Signature checked'; H=$(grep ' demos-node-setup.sh$' SUMS | cut -c1-64); [[ -n $H && $(sha256sum s.sh | cut -c1-64) == $H ]] || { echo '  CHECKSUM FAILED for demos-node-setup.sh. Nothing was run.'; exit 1; }; bash -n s.sh; install -m 700 s.sh $HOME/demos-node-setup.sh; echo '  Downloaded version '${C:0:12}' to '$HOME'/demos-node-setup.sh'; cd /; rm -rf $T" || (
  echo   The download on the VPS failed ^(see the message above^).
  echo   Check that the VPS can reach github.com, then run this again.
  goto :end
)
goto :start

:copylocal
echo ==^> 3/4  Copying the setup script from this computer
scp -P %PORT% -o StrictHostKeyChecking=accept-new -q demos-node-setup.sh %LOGIN%@%IP%:demos-node-setup.sh || (
  echo   Copy failed. Run this again.
  goto :end
)
ssh %OPTS% %LOGIN%@%IP% "sed -i 's/\r$//' ~/demos-node-setup.sh && bash -n ~/demos-node-setup.sh" || (
  echo   The copy on the VPS is damaged. Download demos-node-setup.sh again.
  goto :end
)
echo   Copied to ~/demos-node-setup.sh on the VPS

:start
echo.
echo ==^> 4/4  Starting the setup on the VPS
echo   The setup runs in a tmux session called 'demos-setup' on the VPS. If your connection
echo   drops, it keeps running: run this installer again to get back, or run:
echo     ssh -t -p %PORT% %LOGIN%@%IP% tmux attach -t demos-setup
echo   If the setup changes the SSH port or turns off root login, reconnect with your node user:
echo     ssh -t -p ^<port^> ^<user^>@%IP% sudo tmux attach -t demos-setup
pause
ssh -t %OPTS% %LOGIN%@%IP% "command -v tmux >/dev/null || { echo Installing tmux...; sudo apt-get -o DPkg::Lock::Timeout=600 install -y tmux >/dev/null; }; tmux new-session -A -s demos-setup '%RUN%; echo; echo Setup finished. Type exit to close this window.; exec bash'"
echo.
echo   Back on your computer. Next: log in as your node user and fill in ~/node/.env and the peer list (guide steps 5-8).

:end
echo.
echo   You can close this window now.
