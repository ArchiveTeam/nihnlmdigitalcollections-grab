#!/bin/bash

if ! node -e 'require("jsdom")' 2>/dev/null
then
  echo "Installing Node.js and jsdom..."
  sudo apt-get update
  sudo apt-get install -y --no-install-recommends nodejs node-jsdom || exit 1
  sudo rm -rf /var/lib/apt/lists/*
fi

exit 0
