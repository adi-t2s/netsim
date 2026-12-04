# Client and server nodes for the netsim test rig.
FROM alpine:3.22
RUN apk add --no-cache iproute2 iputils iperf3 curl bind-tools dnsmasq busybox-extras \
 && mkdir -p /srv/www && dd if=/dev/zero of=/srv/www/big.bin bs=1M count=200 2>/dev/null \
 && echo ok > /srv/www/index.html
CMD ["sleep", "infinity"]
