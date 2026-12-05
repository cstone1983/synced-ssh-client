# A throwaway SSH server for the emulator test. Not for real use: it has a
# fixed password and is only ever reachable from the CI runner.
FROM debian:bookworm-slim
RUN apt-get update \
 && apt-get install -y --no-install-recommends openssh-server tmux bash python3 procps less locales \
 && rm -rf /var/lib/apt/lists/* \
 && sed -i 's/# en_US.UTF-8/en_US.UTF-8/' /etc/locale.gen && locale-gen \
 && useradd -m -s /bin/bash tester \
 && echo 'tester:Tester-Pass-123' | chpasswd \
 && mkdir -p /run/sshd /srv/www \
 && echo 'FORWARD-OK-7731' > /srv/www/index.html
COPY test.conf /etc/ssh/sshd_config.d/test.conf
COPY entry.sh /entry.sh
ENV LANG=en_US.UTF-8
EXPOSE 22
CMD ["/bin/sh", "/entry.sh"]
