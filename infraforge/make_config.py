#!/usr/bin/env python3
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
"""Fill infraforge/config.template.json and write the InfraForge config.json.

Only values that pass the checks below are written, so a typo in config.env cannot turn into
an odd stack. The result keeps the template's structure; options switch parts on or off:
  --gpu          adds a second compute environment and queue for g4dn instances
  --workstation  adds the Amazon DCV workstation instance
"""
import argparse
import json
import re
import sys

PAIRS_PER_POOL_KEYS = ("ceNames", "imageTypes", "placementGroupStrategy", "queueNames",
                       "queueCeRefs", "queuePriorities")
STACK_RE = re.compile(r"^[A-Za-z][A-Za-z0-9-]{0,63}$")
REGION_RE = re.compile(r"^[a-z]{2}(-[a-z]+)+-[0-9]+$")
BUCKET_RE = re.compile(r"^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$")
IMAGE_RE = re.compile(r"^[0-9]{12}\.dkr\.ecr\.[a-z0-9-]+\.amazonaws\.com(\.cn)?/[a-z0-9._/-]+:[A-Za-z0-9_.-]{1,128}$")
TYPES_RE = re.compile(r"^[a-z0-9]+\.[a-z0-9]+(,[a-z0-9]+\.[a-z0-9]+)*$")


def fail(message):
    sys.stderr.write("[ERROR] %s\n" % message)
    sys.exit(1)


def check(value, pattern, what):
    if not pattern.match(value):
        fail("invalid %s: %r" % (what, value))
    return value


def build(template, args):
    check(args.stack_name, STACK_RE, "stack name")
    check(args.region, REGION_RE, "region")
    check(args.bucket, BUCKET_RE, "bucket name")
    check(args.image, IMAGE_RE, "container image")
    check(args.instance_types, TYPES_RE, "instance types")
    if not 1 <= args.max_vcpus <= 100000 or not 1 <= args.gpu_max_vcpus <= 100000:
        fail("max vCPUs must be between 1 and 100000")

    cfg = json.loads(json.dumps(template))
    cfg["global"]["stackName"] = args.stack_name
    cfg["global"]["region"] = args.region
    s3 = "s3://" + args.bucket

    forges = cfg["forges"]
    # A fixed key pair name keeps the key pair's CloudFormation logical ID stable. With an empty
    # keyName InfraForge 4fbaa7c derives the ID from an unresolved token whose number changes between
    # runs, so a second deploy over the same stack fails with "AWS::EC2::KeyPair ... already exists".
    forges["ec2"]["defaults"]["keyName"] = args.stack_name
    forges["ec2"]["defaults"]["s3Location"] = s3
    forges["batch"]["defaults"]["s3Location"] = s3

    # The instance id becomes part of the queue, compute environment and job definition names.
    # Using the stack name keeps them apart from any other FLUKA deployment in the same Region.
    batch = forges["batch"]["instances"][0]
    batch["id"] = args.stack_name.lower()
    batch["containerImage"] = args.image
    for key in PAIRS_PER_POOL_KEYS:
        parts = batch[key].split(",")
        batch[key] = ",".join(parts if args.gpu else parts[:1])
    if args.gpu:
        batch["instanceTypes"] = args.instance_types + ";g4dn.xlarge"
        batch["maxvCpus"] = "%d,%d" % (args.max_vcpus, args.gpu_max_vcpus)
    else:
        batch["instanceTypes"] = args.instance_types
        batch["maxvCpus"] = str(args.max_vcpus)

    wanted = []
    if args.workstation:
        wanted.append("nicedcv")
    forges["ec2"]["instances"] = [i for i in forges["ec2"]["instances"] if i["id"] in wanted]
    cfg["enabledForges"] = [batch["id"]] + wanted
    return cfg


def main():
    p = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    p.add_argument("--template", required=True)
    p.add_argument("--out", required=True)
    p.add_argument("--stack-name", required=True)
    p.add_argument("--region", required=True)
    p.add_argument("--bucket", required=True)
    p.add_argument("--image", required=True)
    p.add_argument("--instance-types", required=True)
    p.add_argument("--max-vcpus", type=int, required=True)
    p.add_argument("--gpu-max-vcpus", type=int, default=64)
    p.add_argument("--gpu", action="store_true")
    p.add_argument("--workstation", action="store_true")
    args = p.parse_args()
    with open(args.template, encoding="utf-8") as handle:
        template = json.load(handle)
    cfg = build(template, args)
    with open(args.out, "w", encoding="utf-8") as handle:
        json.dump(cfg, handle, indent=4)
        handle.write("\n")


if __name__ == "__main__":
    main()
