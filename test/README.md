# Tests

`make test` (run by `make validate`) runs only `terraform plan` based cases and the Lambda unit
tests. It reads AWS but creates nothing.

Apply/destroy tests live in `*_apply_test.go` behind the `integration` build tag. They create
billable resources and run only on demand: `make test-apply` (optionally `RUN=<regex>`),
`make test-defaults` or `make test-complete`.
