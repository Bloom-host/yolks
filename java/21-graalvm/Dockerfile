FROM ubuntu:24.04
ENV DEBIAN_FRONTEND=noninteractive

ARG VERSION=21.0.2

ENV LANG='en_US.UTF-8' LANGUAGE='en_US:en' LC_ALL='en_US.UTF-8' ARCH='x64'

RUN apt-get update -y \
  && apt-get install -y --no-install-recommends curl ca-certificates openssl git git-lfs tar sqlite3 fontconfig tzdata locales iproute2 \
  && echo "en_US.UTF-8 UTF-8" >> /etc/locale.gen \
  && locale-gen en_US.UTF-8 \
  && curl --retry 3 -Lfso /tmp/graalvm.tar.gz https://github.com/graalvm/graalvm-ce-builds/releases/download/jdk-${VERSION}/graalvm-community-jdk-${VERSION}_linux-${ARCH}_bin.tar.gz \
  && mkdir -p /opt/java/graalvm \
  && cd /opt/java/graalvm \
  && tar -xf /tmp/graalvm.tar.gz --strip-components=1 \
  && export PATH="/opt/java/graalvm/bin:$PATH" \
  && rm -rf /var/lib/apt/lists/* \
  && rm -rf /tmp/graalvm.tar.gz \
  && git lfs install --system \
  && useradd -d /home/container -m container

ENV JAVA_HOME=/opt/java/graalvm \
    PATH="/opt/java/graalvm/bin:$PATH"

COPY        ./../block-certs.sh ./../blocked.certs /tmp/
RUN         bash /tmp/block-certs.sh && rm /tmp/block-certs.sh /tmp/blocked.certs

COPY        ./../log4shell /tmp/log4shell
RUN         bash /tmp/log4shell/patch.sh && rm -r /tmp/log4shell

USER        container
ENV         USER=container HOME=/home/container
WORKDIR     /home/container

COPY        ./../entrypoint.sh /entrypoint.sh
CMD         [ "/bin/bash", "/entrypoint.sh" ]
