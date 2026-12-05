# From Servers to Less: a serverless portfolio on AWS

A portfolio website with four microservices, first built on EC2 for high availability and then migrated to a fully serverless architecture. Everything is deployed with CloudFormation.

This repository holds the **serverless** version.

![Serverless architecture](diagrams/serverless-architecture.png)

The server-based version it replaced (EC2, ALB and Auto Scaling in private subnets) is in [diagrams/server-based-architecture.png](diagrams/server-based-architecture.png).

## What it does

| Page / feature | How it works                                                                                                             |
| -------------- | ------------------------------------------------------------------------------------------------------------------------ |
| Static website | Private S3 bucket served by CloudFront with Origin Access Control, HTTPS via ACM, custom domain in Route 53              |
| View counter   | `GET /counter`: Lambda increments a DynamoDB counter                                                                     |
| Contact form   | `POST /form`: Lambda publishes the message to SNS, which emails the site owner                                           |
| Blog           | Upload a `.txt` file to S3, an S3 event triggers a Lambda that renders it as HTML. `GET /blog` returns all posts         |
| AWS news       | EventBridge runs a Lambda daily that reads the AWS News Blog RSS feed into DynamoDB. `GET /update` returns the 10 latest |

All routes live in a single **API Gateway HTTP API** on its own domain (`api.`), with CORS restricted to the website domain and throttling enabled.

## Repository layout

```
infrastructure/
  main.yaml            root stack: certificate -> microservices -> API -> website
  stacks/              one nested stack per component
website/               static site (the API URL comes from config.js)
diagrams/              architecture diagrams (.png, editable .drawio)
deploy.sh              package, deploy, upload the site
config.example.env     deploy settings template
```

## Prerequisites

- An AWS account and [AWS CLI v2](https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html) configured with credentials
- A domain with a **public hosted zone in Route 53**
- Bash (Linux, macOS, WSL or Git Bash on Windows)
- Optional: [cfn-lint](https://github.com/aws-cloudformation/cfn-lint) to validate the templates

## Deploy

```bash
cp config.example.env config.env   # then fill in HOSTED_ZONE_ID, CONTACT_EMAIL and your domains
./deploy.sh
```

The first deploy takes about 10 to 20 minutes, mostly for CloudFront and the certificate validation. When it finishes:

1. **Confirm the SNS subscription** in the email you configured, or the contact form messages will not arrive.
2. Open the website URL printed at the end.

Other commands:

```bash
./deploy.sh --site-only            # upload website changes only
./deploy.sh --config prod.env      # use another settings file
cfn-lint infrastructure/main.yaml infrastructure/stacks/*.yaml
```

### Publishing a blog post

```bash
aws s3 cp my-post.txt s3://<BlogUploadBucketName>/
```

The bucket name is printed by `deploy.sh` and listed in the stack outputs.

## Design decisions

- **HTTP API instead of REST API:** about 70% cheaper per request, and CORS is handled by the gateway, so the Lambdas stay simple.
- **A domain for the API:** the website never hard-codes an `execute-api` URL. `deploy.sh` writes `config.js` from the stack output, so the stack can be recreated without editing the site.
- **Least privilege:** each Lambda has its own role, scoped to the one table, bucket or topic it uses and to its own log group.
- **No third-party Lambda layers:** the RSS reader uses only the Python standard library.
- **Cost:** DynamoDB on-demand, 14-day log retention and CloudFront `PriceClass_100`. With no load balancer or instances, there is nothing running 24/7.

## Clean up

S3 buckets must be empty before the stack can delete them:

```bash
aws s3 rm s3://<WebsiteBucketName> --recursive
aws s3 rm s3://<BlogUploadBucketName> --recursive
aws s3 rm s3://<TransformedBucketName> --recursive   # nested BlogStack output
aws cloudformation delete-stack --stack-name portfolio
```

The website bucket is versioned, so empty old versions too (in the console, use **Empty**). Then delete the `<project>-cfn-artifacts-<account-id>` bucket that `deploy.sh` created.

## Background

The server-based architecture comes from a capstone challenge in the [Cloud Mastery Bootcamp](https://digitalcloud.training/cloud-mastery-bootcamp/) by Digital Cloud Training. The microservices were first deployed from the course's starter CloudFormation templates. The serverless redesign, the CloudFormation templates in this repository and the cost analysis are my own take on it.
