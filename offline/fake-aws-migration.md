# Replacing the fake-aws umbrella chart with fake-aws-sqs / fake-aws-sns / fake-aws-s3

wire-server removed the `fake-aws` umbrella chart (wireapp/wire-server#5764). The offline bundles now ship its parts as separate charts: `fake-aws-sqs` and `fake-aws-sns` (default and demo bundles), plus `fake-aws-s3` (demo bundle). The images are the same as before.

New installations need nothing extra: `bin/helm-operations.sh` and the wiab-demo playbook install the separate charts.

Upgrading an installation that has the fake-aws release (check with `helm status fake-aws`):
1. Move the values. Each `fake-aws-<name>:` block in `values/fake-aws/values.yaml` and `values/fake-aws/secrets.yaml` becomes the top level of `values/fake-aws-<name>/values.yaml` (or `secrets.yaml`), without the `fake-aws-<name>:` key and without `enabled:`. Example:
   ```yaml
   # before: values/fake-aws/values.yaml
   fake-aws-sqs:
     queueNames: [...]
   # after: values/fake-aws-sqs/values.yaml
   queueNames: [...]
   ```
   Only install the charts that were enabled in the umbrella: by default fake-aws-sqs and fake-aws-sns; fake-aws-s3 only where `fake-aws-s3.enabled: true` (demo; prod uses external minio); fake-aws-ses was never enabled. Without overrides no values files are needed (the chart defaults match the old ones). `bin/helm-operations.sh` and the wiab-demo playbook do not migrate customised `values/fake-aws/` files.
2. Uninstall the umbrella: `helm uninstall fake-aws --wait`. The new charts create resources with the same names (e.g. services `fake-aws-sqs`, `fake-aws-sns`, `fake-aws-s3`), so helm refuses to install them while the fake-aws release owns those resources. The mocks keep no state worth keeping: queues and SNS applications are recreated on install. SQS/SNS (e.g. gundeck push notifications) are unavailable until step 3 is done.
3. Install the separate charts from the bundle (drop `--values` for files that do not exist):
   ```sh
   helm upgrade --install --wait fake-aws-sqs ./charts/fake-aws-sqs --values ./values/fake-aws-sqs/values.yaml
   helm upgrade --install --wait fake-aws-sns ./charts/fake-aws-sns --values ./values/fake-aws-sns/values.yaml
   # demo only:
   helm upgrade --install --wait fake-aws-s3 ./charts/fake-aws-s3 --values ./values/fake-aws-s3/values.yaml --values ./values/fake-aws-s3/secrets.yaml
   ```
   `bin/helm-operations.sh` does steps 2 and 3 for sqs and sns.
4. wire-server values stay the same: service names and ports do not change (`sqsEndpoint: http://fake-aws-sqs:4568`, `snsEndpoint: http://fake-aws-sns:4575`, `s3Endpoint: http://fake-aws-s3:9000`). Afterwards `values/fake-aws/` can be deleted.
