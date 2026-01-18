#!/bin/bash

# create logs directory
mkdir -p /etc/frr/logs
chown -R frr:frr /etc/frr/logs
chmod 775 /etc/frr/logs

# create internet loopback interface
ip link add internet0 type dummy
ip link set internet0 up
