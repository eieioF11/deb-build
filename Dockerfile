ARG ROS_DISTRO=humble
ARG BASE_IMAGE=ros:${ROS_DISTRO}

FROM ${BASE_IMAGE}

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get install -y --no-install-recommends \
    build-essential \
    ca-certificates \
    curl \
    debhelper \
    dh-python \
    dpkg-dev \
    fakeroot \
    git \
    gnupg \
    python3-all \
    python3-bloom \
    python3-colcon-common-extensions \
    python3-rosdep \
    python3-setuptools \
    && rm -rf /var/lib/apt/lists/*

RUN if [ -x /usr/bin/fakeroot-tcp ]; then \
      update-alternatives --set fakeroot /usr/bin/fakeroot-tcp; \
    fi

RUN if [ ! -f /etc/ros/rosdep/sources.list.d/20-default.list ]; then \
      rosdep init; \
    fi

WORKDIR /workspace

COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh

CMD [ "/entrypoint.sh" ]
