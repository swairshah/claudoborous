#!/usr/bin/env bash
cd "$(dirname "$0")" && exec mix run -e "Malleable.CLI.main()"
