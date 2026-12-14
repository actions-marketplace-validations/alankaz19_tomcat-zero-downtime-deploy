#!/usr/bin/env bash
# Test fixture for the Action: an official tomcat image that also runs sshd.
#   docker run -d -p 8080:8080 -p 2222:22 -v "$PWD":/w:ro -v key.pub:/k.pub:ro tomcat:11.0 bash /w/test/sshd-tomcat.sh
# root and "deployer" both accept the key in /k.pub; deployer may sudo to root, like a deploy
# account that is not the Tomcat user.
set -eu
apt-get update -qq && apt-get install -y -qq openssh-server sudo curl unzip > /dev/null
useradd -m deployer
echo 'deployer ALL=(root) NOPASSWD: ALL' > /etc/sudoers.d/deployer
for h in /root /home/deployer; do
  mkdir -p $h/.ssh && cp /k.pub $h/.ssh/authorized_keys && chmod 700 $h/.ssh && chmod 600 $h/.ssh/authorized_keys
done
chown -R deployer: /home/deployer/.ssh
sed -i 's/autoDeploy="true"/autoDeploy="true" undeployOldVersions="true"/' "$CATALINA_HOME/conf/server.xml"
mkdir -p /run/sshd && /usr/sbin/sshd
exec catalina.sh run
