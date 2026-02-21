#!/bin/sh

# Wrapper designed to run ExUnit tests on local dev environments
echo "Setting up mix environment for test..."
mix test
