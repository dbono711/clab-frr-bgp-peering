#!/bin/bash

ip link set dev eth1 up
ip addr add 100.64.8.2/29 dev eth1
ip route del default
ip route add default via 100.64.8.1

# create service loopback interface
ip link add service0 type dummy
ip link set service0 up
ip addr add 100.64.12.1/24 dev service0
