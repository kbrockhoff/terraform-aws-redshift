# Changelog

## [0.2.0](https://github.com/kbrockhoff/terraform-aws-redshift/compare/v0.1.0...v0.2.0) (2026-12-24)


### ⚠ BREAKING CHANGES

* S3 Tables external schemas are created only for entries with lakeformation_granted = true. When upgrading from 0.1.0, set it in the same apply or the SQL executor drops the existing external schemas.

### Bug Fixes

* move Lake Formation grants outside the module (separation of duties) ([a6b16d0](https://github.com/kbrockhoff/terraform-aws-redshift/commit/a6b16d044b7e1e834f9da02a62de988fc648bbe7))


### Miscellaneous Chores

* bump minor for breaking changes before 1.0 ([e6725e3](https://github.com/kbrockhoff/terraform-aws-redshift/commit/e6725e33de7b6c58dd251712fe96bf55b9efc4e7))

## 0.1.0 (2026-12-24)


### Features

* add HTTPS egress to looked-up database security groups for S3 Tables ([15820b7](https://github.com/kbrockhoff/terraform-aws-redshift/commit/15820b7938e28ac5b96b9c2421c9c14822dd0e96))
* add Redshift Serverless data warehouse module ([933d34a](https://github.com/kbrockhoff/terraform-aws-redshift/commit/933d34a46eba0e741047131cfc18e04d344e97d1))
* **cost-estimation:** estimate Redshift Serverless monthly cost ([7cf4d66](https://github.com/kbrockhoff/terraform-aws-redshift/commit/7cf4d66669dd552a6072dc19215e4ab0f3572a32))
* **deployer:** least privilege CI/CD policies for redshift ([c4352c1](https://github.com/kbrockhoff/terraform-aws-redshift/commit/c4352c1f9e0bd3b78f9926d1fab7d9980293f9bf))
* **examples:** exercise the serverless warehouse in defaults and complete examples ([136a904](https://github.com/kbrockhoff/terraform-aws-redshift/commit/136a904047d1cc220d105cee0d2e968523284856))
* **examples:** optional deployer_role_arn for the module providers ([2118c3e](https://github.com/kbrockhoff/terraform-aws-redshift/commit/2118c3e14d01e3c43d04dc2949275948bac841af))
* **functions:** add sql_executor and warehouse_ops Lambda functions ([b808c5c](https://github.com/kbrockhoff/terraform-aws-redshift/commit/b808c5cb4afd2f3076667ac2896a2b5522d47d7c))
* Redshift Serverless data warehouse module (spec 001) ([6ec5940](https://github.com/kbrockhoff/terraform-aws-redshift/commit/6ec5940cf418599c9bb94cec3cba7d7fb1feac84))


### Bug Fixes

* address PR [#1](https://github.com/kbrockhoff/terraform-aws-redshift/issues/1) review findings ([bdbb260](https://github.com/kbrockhoff/terraform-aws-redshift/commit/bdbb26017f3d42cf063926ed6a50f208c93ddb82))
* create usage limits after other workgroup operations ([a301f3a](https://github.com/kbrockhoff/terraform-aws-redshift/commit/a301f3a7da4a78b672793d27fdca55a5a5461b42))
* **deployer:** add permissions found missing by the deployer-role test run ([3634a01](https://github.com/kbrockhoff/terraform-aws-redshift/commit/3634a014b5595dca3ab6018b3d984f4a571b3b86))
* **functions:** settle the workgroup around warehouse operations and retry busy Data API calls ([6ca5678](https://github.com/kbrockhoff/terraform-aws-redshift/commit/6ca567822bfba7eaa40260f6784dcca9398142f3))
* gate endpoint access, custom domain and snapshots through warehouse_ops ([75090f8](https://github.com/kbrockhoff/terraform-aws-redshift/commit/75090f8e8182072d64685ca7851e4f9e88a2b09e))
* let the restore use the snapshot's KMS key ([0e251fe](https://github.com/kbrockhoff/terraform-aws-redshift/commit/0e251fe6fd0e42289f1e8a164cb25e781a4e70dc))
* refuse a protected destroy before any module resource is removed ([4483a14](https://github.com/kbrockhoff/terraform-aws-redshift/commit/4483a1409699cf7edb5fd62c49f22e56a2af9054))
* take the final snapshot before the SQL executor drops declared objects ([e18038a](https://github.com/kbrockhoff/terraform-aws-redshift/commit/e18038a982d70c6d4cc06b184d8bb0c2a9b26f36))


### Documentation

* ratify principles v1.0.0 for Redshift module ([1ca1208](https://github.com/kbrockhoff/terraform-aws-redshift/commit/1ca12082933508f070f8423e47d3f883ea9577e7))

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).
