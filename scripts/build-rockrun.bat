@echo off
setlocal DisableDelayedExpansion
:: build-rockrun.bat - build rockrun.exe in the VM against the bundled
:: orx.dll. The repository is shared at c:/Users/vagrant/shared.
::
:: Rockrun needs two things next to its own sources:
::   * Norx (Nim wrapper for ORX) - cloned by the build-orx provisioner
::     into %BUILD_ROOT%\norx, used through NORX_DIR in config.nims.
::   * enetnim (ENet bindings) + the ENet C library - ENet is a *runtime*
::     dependency of network play, so it has to be linked in on Windows
::     too (libenet.a built here, headers in %ENET_ROOT%\include).
:: Nothing is fetched through nimble: an exported tree has no .git, which
:: makes `nimble install -d -y` fail with `git ls-files` exit 128.
set BUILD_ROOT=C:\Users\vagrant
set ENET_ROOT=%BUILD_ROOT%\enet
set SHARED=%~1
if "%SHARED%"=="" set SHARED=C:\Users\vagrant\shared

:: WinRM sessions do not inherit the interactive session PATH - add the
:: tools explicitly (installed by scripts/windows-setup.bat).
set "PATH=%PROGRAMFILES%\Nim\bin;%PROGRAMFILES%\Git\cmd;%ALLUSERSPROFILE%\chocolatey\bin;%PATH%"
:: MinGW from Chocolatey lives outside the interactive PATH as well.
if exist "C:\ProgramData\mingw64\mingw64\bin\gcc.exe" set "PATH=C:\ProgramData\mingw64\mingw64\bin;%PATH%"

echo === Building Rockrun (Windows) ===

if not exist "%BUILD_ROOT%\norx" (
    echo ERROR: norx not found - run makeorxwindows.sh / build-orx first
    exit /b 1
)

:: --- ENet C library (once per VM) ---------------------------------------
if not exist "%ENET_ROOT%\libenet.a" (
    echo Building ENet in %ENET_ROOT% ...
    if not exist "%ENET_ROOT%" mkdir "%ENET_ROOT%"
    pushd "%ENET_ROOT%"
    if not exist callbacks.c (
        powershell -NoProfile -Command "Invoke-WebRequest -UseBasicParsing -OutFile enet.tar.gz 'https://github.com/lsalzman/enet/archive/refs/tags/v1.3.18.tar.gz'"
        if errorlevel 1 (
            echo ERROR: could not download ENet sources
            popd & exit /b 1
        )
        tar -xzf enet.tar.gz --strip-components=1
    )
    gcc -O2 -c -Iinclude callbacks.c compress.c host.c list.c packet.c peer.c protocol.c win32.c
    if errorlevel 1 (
        echo ERROR: ENet compile failed
        popd & exit /b 1
    )
    ar rcs libenet.a callbacks.o compress.o host.o list.o packet.o peer.o protocol.o win32.o
    if errorlevel 1 (
        echo ERROR: ENet archive failed
        popd & exit /b 1
    )
    popd
)

:: --- enetnim bindings (staged as build/winbuild by makewindows.sh, or
:: copied from the enetnim checkout in the shared folder) -------------
:: The shared folder is where nim looks for the sources; the bindings are
:: the same hand-written ones the Linux build uses (ENETNIM_DIR).
if not exist "%SHARED%\build\winbuild\enetnim\src\enet.nim" (
    echo ERROR: enetnim sources missing from %SHARED%\build\winbuild\enetnim
    echo        run makewindows.sh, which stages them from ~/git/enetnim
    exit /b 1
)

cd /d "%SHARED%"

:: norx is a dependency for compile; the dll comes from the shared build dir
set NORX_DIR=%BUILD_ROOT%\norx
set ENETNIM_DIR=%SHARED%\build\winbuild\enetnim
set ENET_INCLUDE=%ENET_ROOT%/include
set ENET_LIBDIR=%ENET_ROOT%

:: --parallelBuild:1 keeps the 4 GB VM from running out of memory in gcc.
:: ws2_32 (winsock) is what ENet's Win32 port links against.
nim c -d:release --parallelBuild:1 ^
    --passL:"%SHARED%\build\orx\orx.dll" ^
    --passL:-lws2_32 --passL:-lwinmm --passL:-liphlpapi ^
    -o:"%SHARED%\build\rockrun.exe" src\rockrun.nim
if %errorLevel% neq 0 (
    echo ERROR: rockrun build failed
    exit /b 1
)

strip "%SHARED%\build\rockrun.exe"
echo === Rockrun build done: %SHARED%\build\rockrun.exe ===
endlocal
