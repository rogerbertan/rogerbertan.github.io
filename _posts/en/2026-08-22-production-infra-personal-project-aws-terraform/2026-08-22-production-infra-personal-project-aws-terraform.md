---
title: "Production infrastructure for a personal project: OIDC, Terraform and the real cost of AWS"
description: "A pipeline with no Access Key stored as a secret, the Terraform bootstrap problem, and a US$100 bill that arrives even with zero traffic"
date: 2026-08-22 10:00:00 -0300
ref: infra-aws-terraform
categories: [Backend, Arquitetura]
tags: [aws, terraform, oidc, ecs, ci-cd, seguranca, devops]
image:
  path: /assets/img/posts/2026-08-22-infra-producao-projeto-pessoal-aws-terraform/infra-aws-terraform.webp
  alt: Production infrastructure on AWS, created with Terraform
---

Hey everyone!

In the last few weeks I worked on a personal project, but I treated its infrastructure as if it were a real production system. It is a personal finance API called [Budget Planner](https://github.com/rogerbertan/budget-planner), and the API was not the interesting part. Everything around it was: how it is deployed, how it is protected, and what happens when it breaks.

This post is about the infrastructure: how the pipeline authenticates without a fixed secret, the chicken-and-egg problem with Terraform, and the bill at the end of the month. The decisions on the application side are in the [next post](/en/posts/stateless-api-ecs-jwt-data-isolation-rate-limit/).

---

## The design

![Diagram of the infrastructure on AWS](/assets/img/posts/2026-08-22-infra-producao-projeto-pessoal-aws-terraform/infra-aws-diagram.webp){: w="1600" h="1350" }
_Two Fargate tasks in a private subnet, the ALB in a public one, and RDS with no route to the internet._

The important thing in the diagram is what is **not** exposed. Only the load balancer accepts traffic from the internet. The tasks and the database live in private subnets, with no public IP.

This is enforced by a chain of security groups. Each group allows access from the **previous group**, not from a range of IPs:

```hcl
resource "aws_security_group" "ecs" {
  ingress {
    from_port       = 8080
    to_port         = 8080
    protocol        = "tcp"
    security_groups = [aws_security_group.load_balancer.id]
  }
}

resource "aws_security_group" "rds" {
  ingress {
    from_port       = 5432
    to_port         = 5432
    protocol        = "tcp"
    security_groups = [aws_security_group.ecs.id]
  }
}
```
{: file='infra/networks.tf' }

Note the use of `security_groups` instead of `cidr_blocks`. Port 8080 only accepts traffic from the ALB, and port 5432 only accepts traffic from ECS. No CIDR is open, so even if someone finds the internal address of the database, there is no path to it. The rule also keeps working if the subnets get new IP ranges, because it points to an identity, not to a range that someone must remember to update.

---

## A leaked Access Key stays valid

The traditional way to give a pipeline access to AWS is to create an IAM user and save its Access Key as a secret. The problem is the life cycle: that key does not expire. If it leaks in a log, a fork or the history of a commit, it stays valid until someone notices and revokes it by hand. The time between the leak and the revocation is pure luck.

OIDC turns this around. GitHub issues a signed token that describes who is running the job, and AWS exchanges this token for credentials that expire in minutes. No long-lived secret is stored anywhere.

In the workflow, this is two permission lines and one step:

```yaml
    permissions:
      id-token: write
      contents: read
    steps:
      - name: Configure AWS credentials
        uses: aws-actions/configure-aws-credentials@v4
        with:
          role-to-assume: ${{ secrets.AWS_GITHUB_OIDC_ROLE_ARN }}
          aws-region: us-east-1
```
{: file='.github/workflows/ci-cd.yml' }

`id-token: write` allows the job to request the token. It is declared per job, so the test job does not get this ability. `AWS_GITHUB_OIDC_ROLE_ARN` is not really a secret: it is the ARN of a role, a public identifier. If it leaks, it is useless on its own, because the trust policy on the other side is what decides.

In Terraform, the first step is to register GitHub as a trusted issuer:

```hcl
resource "aws_iam_openid_connect_provider" "github_oidc" {
  url            = "https://token.actions.githubusercontent.com"
  client_id_list = ["sts.amazonaws.com"]
}
```
{: file='infra/github-oidc.tf' }
{: .nolineno }

Then the role, with the condition that does all the work:

```hcl
        Condition = {
          StringEquals = {
            "token.actions.githubusercontent.com:aud" = "sts.amazonaws.com"
          }
          StringLike = {
            "token.actions.githubusercontent.com:sub" = [
              "repo:${var.github-repo}:ref:refs/heads/main",
              "repo:${var.github-repo}:pull_request"
            ]
          }
        }
```
{: file='infra/iam.tf' }

`aud` confirms that the token was issued for AWS STS. `sub` describes **who** is asking: GitHub fills this field with the repository and the ref that started the job.

Without this condition, any workflow from any GitHub repository could assume your role. The provider only says that GitHub is a trusted issuer. The `sub` is what separates "I trust GitHub" from "I trust this repository, on this branch".

> The second entry exists because the infrastructure pipeline runs `terraform plan` on pull requests and posts the plan as a comment. A pull request has a different `sub` from a push, so it must be allowed explicitly.
{: .prompt-info }

---

## The bootstrap problem

Here is the part that tutorials skip: the Terraform code that creates the OIDC role needs credentials to run the first time.

It is a chicken-and-egg problem with two layers. The pipeline can only authenticate if the role exists, and the role only exists if someone runs Terraform. Terraform also needs a place to store its state, and that place is an S3 bucket that must also exist first.

The bucket comes from a separate Terraform project. That project uses local state, because there is no remote place to store it yet:

```hcl
terraform {
  backend "s3" {
    bucket = "tfstate-backend-<account-id>"
    key    = "budgetplanner/state/terraform.tfstate"
    region = "us-east-1"
  }
}
```
{: file='infra/backend.tf' }
{: .nolineno }

My solution was to accept a manual bootstrap and document it as a one-time step, instead of pretending that the pipeline creates everything from zero:

1. `cd infra/bootstrap && terraform apply` creates the state bucket, using local credentials.
2. `cd infra && terraform apply` creates everything else, including the OIDC provider and the role.
3. The role ARN becomes the `AWS_GITHUB_OIDC_ROLE_ARN` secret on GitHub.
4. From this point, the pipeline can run on its own.

In a new AWS account, you must repeat these four steps. You cannot automate them without already having a credential, and a credential is exactly what we are trying to remove.

To be honest, the bootstrap state stayed local and is committed to the repository. It only describes an empty bucket, so the risk is low, but it is a real inconsistency with the rest of the design, and I prefer to write it down instead of hiding it.

---

## Secrets that never touch the state

The Terraform state stores, in plain text, everything that resources return. If you declare a password in a `.tf` file, it goes into the state, and the state lives in a bucket.

RDS solves this by creating the password on the AWS side:

```hcl
resource "aws_db_instance" "budgetplanner-db" {
  engine                      = "postgres"
  engine_version              = "18.4"
  instance_class              = "db.t4g.micro"
  username                    = "postgres"
  manage_master_user_password = true
  db_subnet_group_name        = aws_db_subnet_group.db_subnet_group.name
  vpc_security_group_ids      = [aws_security_group.rds.id]
}
```
{: file='infra/rds.tf' }

`manage_master_user_password = true` makes AWS create the password and store it in Secrets Manager. There is no password attribute in the code or in the state, only a reference to the ARN.

The task definition reads this secret, and the value never passes through Terraform:

```hcl
      secrets = [
        {
          name      = "DB_PASSWORD"
          valueFrom = "${aws_db_instance.budgetplanner-db.master_user_secret[0].secret_arn}:password::"
        }
      ]
```
{: file='infra/ecs.tf' }

The difference between `environment` and `secrets` is where the value is resolved. A value in `environment` is literal and anyone can see it with `describe-task-definition`. A value in `secrets` is a pointer: the ECS agent fetches the real value when it starts the container. The `:password::` suffix selects one field from the JSON, so the container does not receive the whole document.

---

## The alarm you don't learn to ignore

Without a log group, container logs only exist while the task is alive. Every deploy deletes them, including the trace of the problem that caused the restart.

The most useful alarm is the one for 5xx errors on the ALB:

```hcl
resource "aws_cloudwatch_metric_alarm" "alb_5xx" {
  metric_name         = "HTTPCode_Target_5XX_Count"
  namespace           = "AWS/ApplicationELB"
  period              = 60
  statistic           = "Sum"
  threshold           = 5
  treat_missing_data  = "notBreaching"

  dimensions = {
    LoadBalancer = aws_lb.application_load_balancer.arn_suffix
    TargetGroup  = aws_lb_target_group.budgetplanner-tg.arn_suffix
  }

  alarm_actions = [aws_sns_topic.alarms.arn]
  ok_actions    = [aws_sns_topic.alarms.arn]
}
```
{: file='infra/cloudwatch.tf' }

Three details make the difference between a useful alarm and one that nobody reads.

`treat_missing_data = "notBreaching"` treats missing data as a healthy state. In a project without constant traffic, many minutes have no requests at all. By default, CloudWatch would treat this as missing data and create noise.

`ok_actions` sends a message when things are back to normal. Without it, you get an alert when something breaks, and then you must open the console to check if it recovered.

The dimensions use `arn_suffix`, not `arn`, because that is the format the ALB metrics expect. With the full ARN, the alarm is created without any error and never finds data.

---

## The bill that arrives even with zero traffic

This was the lesson I expected the least. Observability is cheap: native metrics are free, SNS is free up to one thousand notifications, the dashboard is free, the alarm costs US$0.10, plus a few dollars for logs. Less than US$5 per month.

The infrastructure is a different story:

| Item | Approximate monthly cost |
|---|---|
| AWS Fargate (2 tasks, 0.5 vCPU / 1GB, 730h) | US$36.04 |
| Amazon RDS for PostgreSQL (`db.t4g.micro`, 10GB) | US$13.98 |
| Elastic Load Balancing (1 ALB) | US$16.45 |
| NAT Gateway (fixed fee, private subnets) | ~US$33.00 |
| **Estimated total** | **~US$99.50/month** |

About one hundred dollars per month for an API that receives no requests at all. Two tasks, a load balancer and a managed database charge for every hour they exist, not for how much they are used.

The item that surprised me most was the NAT Gateway. It does not look important in the diagram, and it is the second most expensive item. It exists for one specific reason: resources in a private subnet have no route to the internet, but ECS needs to reach ECR to download the image. The NAT gives them a way out without allowing anything in.

In other words, putting ECS in a private subnet, which is the right security decision, is what adds the US$33. Here, security and cost are the same line of Terraform.

> This estimate does not include the free tier. Fargate never had a free quota, and RDS and ALB are only free for twelve months in a new account. This is why the number often surprises people who based their math on older experiences with EC2.
{: .prompt-info }

There are other options: VPC endpoints for ECR instead of the NAT, a single task, or App Runner instead of ECS. All of them change the design. I chose to keep the design and pay, because my goal was to learn the production format, not to reduce the bill.

---

## Conclusion

No single decision is the lesson. What changed the way I work was writing the "why" next to the "how", and recording **where each choice breaks**. The most useful paragraph in the project documentation is not the one that explains how something works. It is the one that admits the limits: the bootstrap state in the repository, and the NAT that exists for security and costs a lot.

One warning: treating a personal project like production is not advice for everyone. If your goal is to validate an idea quickly, spending one hundred dollars per month on idle infrastructure is a waste of money, and a container on a cheap VM is enough. I paid this bill because I wanted to learn the format with my own hands, not because every personal project needs it.

If you decide to go this way, first define what you want to learn. That is what separates learning from a monthly bill you forget to cancel.

In the [next post](/en/posts/stateless-api-ecs-jwt-data-isolation-rate-limit/) I look at the other side: why running two tasks behind an ALB shaped the design of the API authentication.

---

## Technical references

* [Budget Planner repository](https://github.com/rogerbertan/budget-planner). Full code of the API and the Terraform, with the decisions documented in the README.
* [Project deploy guide](https://github.com/rogerbertan/budget-planner/blob/main/docs/deploy.md). Step-by-step provisioning, the manual bootstrap, and troubleshooting for the most common errors.
* [Project CI/CD documentation](https://github.com/rogerbertan/budget-planner/blob/main/docs/ci-cd.md). The two workflows and an analysis of the chicken-and-egg problem.
* [Project observability documentation](https://github.com/rogerbertan/budget-planner/blob/main/docs/observability.md). Alarms, dashboard, and how the cost tables were calculated.
* [Configuring OpenID Connect in Amazon Web Services](https://docs.github.com/en/actions/deployment/security-hardening-your-deployments/configuring-openid-connect-in-amazon-web-services). GitHub documentation about the token claims and the trust policy conditions.
* [aws-actions/configure-aws-credentials](https://github.com/aws-actions/configure-aws-credentials). The action that exchanges the OIDC token for temporary credentials.
* [Passing sensitive data to an ECS container](https://docs.aws.amazon.com/AmazonECS/latest/developerguide/specifying-sensitive-data.html). How the `secrets` field reads values from Secrets Manager.
* [AWS Pricing Calculator](https://calculator.aws/#/). The tool I used for the cost estimates.
