#
# Copyright (c) 2021 Matthew Penner
#
# Permission is hereby granted, free of charge, to any person obtaining a copy
# of this software and associated documentation files (the "Software"), to deal
# in the Software without restriction, including without limitation the rights
# to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
# copies of the Software, and to permit persons to whom the Software is
# furnished to do so, subject to the following conditions:
#
# The above copyright notice and this permission notice shall be included in all
# copies or substantial portions of the Software.
#
# THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
# IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
# FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
# AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
# LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
# OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
# SOFTWARE.
#

# Forge 1.13-1.16.5 before 36.2.26 (ModLauncher < 8.1.3) crashes on Java 8u321+ / 11.0.14+
# with NoSuchMethodError: ManifestEntryVerifier.<init>. The image ships the last working JDK
# in /opt/java/legacy and the entrypoint switches to it only for those servers.
#
# @see https://github.com/McModLauncher/modlauncher/issues/91

FROM        --platform=$TARGETOS/$TARGETARCH eclipse-temurin:11.0.13_8-jdk-focal AS legacy

FROM        --platform=$TARGETOS/$TARGETARCH eclipse-temurin:11-jdk-jammy

LABEL       author="Matthew Penner" maintainer="matthew@pterodactyl.io"

LABEL       org.opencontainers.image.source="https://github.com/pterodactyl/yolks"
LABEL       org.opencontainers.image.licenses=MIT

RUN 		apt-get update -y \
 			&& apt-get install -y lsof curl ca-certificates openssl git git-lfs tar sqlite3 fontconfig libfreetype6 tzdata iproute2 libstdc++6 \
 			&& git lfs install --system \
 			&& useradd -d /home/container -m container

COPY        --from=legacy /opt/java/openjdk /opt/java/legacy

COPY        ./../patch-jdks.sh ./../blocked.certs /tmp/
RUN         bash /tmp/patch-jdks.sh && rm /tmp/patch-jdks.sh /tmp/blocked.certs

RUN         --mount=type=bind,source=log4shell,target=/tmp/log4shell,readonly \
            bash /tmp/log4shell/patch.sh /opt/java/legacy

USER        container
ENV         USER=container HOME=/home/container
WORKDIR     /home/container

COPY        ./../entrypoint.sh /entrypoint.sh
CMD         [ "/bin/bash", "/entrypoint.sh" ]
