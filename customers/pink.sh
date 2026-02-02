#!/bin/bash

ip link set dev eth1 up
ip addr add 100.64.21.2/29 dev eth1
ip route del default
ip route add default via 100.64.21.1
