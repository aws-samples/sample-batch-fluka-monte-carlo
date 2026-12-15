# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
#
# FLUKA container image for AWS Batch.
#
# FLUKA is NOT included in this repository. Download the Debian packages yourself from
# https://fluka.cern (registration and acceptance of the FLUKA licence required) and put
# them in this directory before building (see README.md in this directory): the FLUKA
# program package and, if you use them, the optional data packages. All *.deb files here are
# installed with one dpkg call.
#
# The resulting image contains licensed software. Push it to a PRIVATE registry only.
#
# Build (done for you by scripts/build_and_push.sh):
#   docker build --platform linux/amd64 -t fluka:4.5.2 .

FROM public.ecr.aws/ubuntu/ubuntu:24.04

ARG BUILD_DATE=unknown
ARG AWSCLI_VERSION=2.22.0

LABEL description="FLUKA Monte Carlo simulation environment for AWS Batch (sample, non-production)"
LABEL org.opencontainers.image.created="${BUILD_DATE}"

# 1. Compiler and run-time libraries (gfortran is needed to compile user routines in the container)
RUN apt-get update && apt-get install -y --no-install-recommends \
        gfortran \
        libgfortran5 \
        libquadmath0 \
        libstdc++-13-dev \
        zlib1g-dev \
        ca-certificates \
        curl \
        unzip \
    && rm -rf /var/lib/apt/lists/*

# 2. AWS CLI v2, pinned so the image is reproducible
RUN curl -fsSL "https://awscli.amazonaws.com/awscli-exe-linux-x86_64-${AWSCLI_VERSION}.zip" -o /tmp/awscliv2.zip \
    && unzip -q /tmp/awscliv2.zip -d /tmp \
    && /tmp/aws/install \
    && rm -rf /tmp/awscliv2.zip /tmp/aws \
    && aws --version

# 3. FLUKA from the packages you downloaded (all .deb files in this directory)
COPY *.deb /tmp/debs/
RUN dpkg -i /tmp/debs/*.deb && rm -rf /tmp/debs

# 4. Fail the build if the tool chain is not complete
RUN test -x /usr/local/fluka/bin/rfluka \
    && test -x /usr/local/fluka/bin/fff \
    && test -x /usr/local/fluka/bin/lfluka \
    && test -x /usr/local/fluka/bin/ldpmqmd \
    && test -d /usr/local/fluka/data \
    && echo "FLUKA tool chain verification passed"

ENV FLUKA=/usr/local/fluka
ENV PATH="${FLUKA}/bin:${PATH}"
ENV LD_LIBRARY_PATH="/usr/local/fluka/lib"

# 5. Run as a normal user
RUN useradd -m fluka \
    && mkdir -p /work \
    && chown fluka:fluka /work

# The entry script lives outside the working directory, so it is never uploaded with the results.
COPY run_fluka.sh /usr/local/bin/run_fluka.sh
RUN chmod 0755 /usr/local/bin/run_fluka.sh

USER fluka
WORKDIR /work

ENTRYPOINT ["run_fluka.sh"]
CMD ["simulate"]
