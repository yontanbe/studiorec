#!/bin/bash
cd "$(dirname "$0")"
./install.sh 2>&1 | tee install.log
