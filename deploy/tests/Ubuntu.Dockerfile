FROM mcr.microsoft.com/dotnet/aspnet:10.0-noble AS runtime
FROM ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive container=docker
RUN apt-get update && apt-get install -y --no-install-recommends \
    ansible-core ca-certificates curl iproute2 libicu74 libssl3t64 libstdc++6 openssh-server \
    openssl postgresql-16 sudo systemd systemd-sysv zlib1g && rm -rf /var/lib/apt/lists/*
COPY --from=runtime /usr/share/dotnet /usr/share/dotnet
RUN ln -s /usr/share/dotnet/dotnet /usr/bin/dotnet
RUN apt-get update && apt-get install -y --no-install-recommends dbus && rm -rf /var/lib/apt/lists/*
STOPSIGNAL SIGRTMIN+3
CMD ["/sbin/init"]
