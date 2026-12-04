# OpenWrt router node for the netsim test rig.
# Same userspace packages as image/build.sh. Kernel features come from the host kernel.
FROM openwrt/rootfs:armsr-armv8-SNAPSHOT
RUN mkdir -p /var/lock /var/run && apk update && apk add \
      tc-full uhttpd uhttpd-mod-ucode \
      ucode ucode-mod-fs ucode-mod-uloop ucode-mod-ubus ucode-mod-uci ucode-mod-socket ucode-mod-digest \
      conntrack \
 && apk del dnsmasq && apk add dnsmasq-full \
 # Containers can't set dnsmasq's jail capabilities; the real router can.
 && sed -i 's|^\tprocd_set_param capabilities /etc/capabilities/dnsmasq.json|\t: # rig: no capabilities in container|' /etc/init.d/dnsmasq \
 && grep -q 'rig: no capabilities' /etc/init.d/dnsmasq
CMD ["/sbin/init"]
