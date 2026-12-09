# azul/prime is a JRE, so the Log4Shell agent is compiled in a JDK stage.
FROM --platform=$BUILDPLATFORM eclipse-temurin:8-jdk-jammy AS log4shell
COPY ./../log4shell /tmp/log4shell
RUN bash /tmp/log4shell/patch.sh

FROM --platform=$TARGETOS/$TARGETARCH azul/prime:21
ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update -y \
	&& apt-get install -y lsof curl ca-certificates openssl git git-lfs tar sqlite3 fontconfig libfreetype6 tzdata iproute2 libstdc++6 \
	&& git lfs install --system \
	&& useradd -d /home/container -m container

COPY        ./../block-certs.sh ./../blocked.certs /tmp/
RUN         bash /tmp/block-certs.sh && rm /tmp/block-certs.sh /tmp/blocked.certs

COPY        --from=log4shell /opt/log4shell /opt/log4shell
COPY        ./../log4shell /tmp/log4shell
RUN         bash /tmp/log4shell/patch.sh && rm -r /tmp/log4shell

USER        container
ENV         USER=container HOME=/home/container
WORKDIR     /home/container

COPY        ./../entrypoint.sh /entrypoint.sh
CMD         [ "/bin/bash", "/entrypoint.sh" ]
