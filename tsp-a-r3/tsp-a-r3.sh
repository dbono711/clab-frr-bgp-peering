#!/bin/bash

# create logs directory
mkdir -p /etc/frr/logs
chown -R frr:frr /etc/frr/logs
chmod 775 /etc/frr/logs

# delete default route
ip route del default

# start hsflowd (built into the frr-hsflowd image; config bound from
# tsp-a-r3/hsflowd.conf). It daemonizes itself, so this returns immediately.
hsflowd
