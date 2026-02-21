@echo off
REM ============================================================================
REM zeroclaw_beam — One-Command Bootstrap (Windows)
REM ============================================================================
REM
REM Usage:
REM   setup.bat
REM
REM Requires: Elixir + Erlang installed (via scoop, chocolatey, or manual install)
REM ============================================================================

echo.
echo ======================================
echo  zeroclaw_beam — Setup
echo ======================================
echo.

REM ---- Check prerequisites ----
where elixir >nul 2>&1
if %ERRORLEVEL% neq 0 (
    echo [ERROR] Elixir not found. Install it first:
    echo   scoop install elixir
    echo   — or —
    echo   choco install elixir
    echo   — or —
    echo   https://elixir-lang.org/install.html
    exit /b 1
)

echo [OK] Elixir found

REM ---- Environment file ----
if not exist .env (
    if exist .env.template (
        copy .env.template .env >nul
        echo [OK] Created .env from template — edit it with your API keys
    )
) else (
    echo [OK] .env already exists
)

REM ---- Dependencies ----
echo [..] Installing Hex + Rebar...
call mix local.hex --force --if-missing
call mix local.rebar --force --if-missing

echo [..] Fetching dependencies...
call mix deps.get

echo [..] Compiling...
call mix compile

REM ---- Database ----
echo [..] Setting up database...
if not exist data mkdir data
call mix ecto.create --quiet 2>nul
call mix ecto.migrate --quiet

REM ---- Done ----
echo.
echo ======================================
echo  zeroclaw_beam is ready!
echo ======================================
echo.
echo   1. Edit .env with your API keys
echo   2. Run: iex -S mix
echo.
echo   Gateway: http://localhost:4000
echo.
