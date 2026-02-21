#!/bin/sh

# Setup, get deps and start the application in attached foreground mode.
# Usually you would start this within a screen or tmux session, 
# or use `iex -S mix` to open a REPL attached to the system.

echo "Fetching dependencies..."
mix deps.get

echo "Compiling..."
mix compile

echo "Starting Zeroclaw Beam on iex REPL..."
iex -S mix
