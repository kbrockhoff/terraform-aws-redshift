//go:build integration

// Apply tests: billable, run only with -tags integration (make test-apply).

package test

import (
	"context"
	"fmt"
	"testing"
	"time"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/service/cloudwatch"
	cwtypes "github.com/aws/aws-sdk-go-v2/service/cloudwatch/types"
	"github.com/aws/aws-sdk-go-v2/service/sns"
	"github.com/aws/aws-sdk-go-v2/service/sqs"
	sqstypes "github.com/aws/aws-sdk-go-v2/service/sqs/types"
	"github.com/gruntwork-io/terratest/modules/terraform"
	"github.com/stretchr/testify/require"
)

// An alarm reaches the alarm topic within 5 minutes (spec SLO Alerting, FR-035). The UAT
// profile turns alarms on. Billable.
func TestAlarmDelivery(t *testing.T) {
	t.Parallel()
	cfg := awsConfig(t)
	ctx := context.Background()
	opts := copiedOptions(t, planFixture, map[string]interface{}{
		"name_prefix":      generateTestNamePrefix("alm"),
		"environment_type": "UAT",
		"backup_config":    map[string]interface{}{"final_snapshot": false},
	})
	defer terraform.Destroy(t, opts)
	terraform.InitAndApply(t, opts)
	ci := readConnectionInfo(t, opts)
	topic := terraform.Output(t, opts, "alarm_topic_arn")

	// Temporary queue subscribed to the topic
	sq := sqs.NewFromConfig(cfg)
	q, err := sq.CreateQueue(ctx, &sqs.CreateQueueInput{QueueName: aws.String(ci.NamespaceName + "-alarm-test")})
	require.NoError(t, err)
	defer sq.DeleteQueue(ctx, &sqs.DeleteQueueInput{QueueUrl: q.QueueUrl})
	attrs, err := sq.GetQueueAttributes(ctx, &sqs.GetQueueAttributesInput{QueueUrl: q.QueueUrl, AttributeNames: []sqstypes.QueueAttributeName{sqstypes.QueueAttributeNameQueueArn}})
	require.NoError(t, err)
	queueArn := attrs.Attributes[string(sqstypes.QueueAttributeNameQueueArn)]
	policy := fmt.Sprintf(`{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"sns.amazonaws.com"},"Action":"sqs:SendMessage","Resource":"%s","Condition":{"ArnEquals":{"aws:SourceArn":"%s"}}}]}`, queueArn, topic)
	_, err = sq.SetQueueAttributes(ctx, &sqs.SetQueueAttributesInput{QueueUrl: q.QueueUrl, Attributes: map[string]string{"Policy": policy}})
	require.NoError(t, err)

	sub, err := sns.NewFromConfig(cfg).Subscribe(ctx, &sns.SubscribeInput{
		TopicArn: aws.String(topic), Protocol: aws.String("sqs"), Endpoint: aws.String(queueArn),
		Attributes: map[string]string{"RawMessageDelivery": "true"}, ReturnSubscriptionArn: true,
	})
	require.NoError(t, err)
	defer sns.NewFromConfig(cfg).Unsubscribe(ctx, &sns.UnsubscribeInput{SubscriptionArn: sub.SubscriptionArn})

	alarm := ci.WorkgroupName + "-compute-capacity"
	_, err = cloudwatch.NewFromConfig(cfg).SetAlarmState(ctx, &cloudwatch.SetAlarmStateInput{
		AlarmName: aws.String(alarm), StateValue: cwtypes.StateValueAlarm, StateReason: aws.String("alarm delivery test"),
	})
	require.NoError(t, err)

	eventually(t, 5*time.Minute, time.Second, "alarm message on the topic", func() bool {
		msgs, err := sq.ReceiveMessage(ctx, &sqs.ReceiveMessageInput{QueueUrl: q.QueueUrl, WaitTimeSeconds: 20, MaxNumberOfMessages: 10})
		if err != nil {
			return false
		}
		for _, m := range msgs.Messages {
			if containsAll(aws.ToString(m.Body), alarm, "ALARM") {
				return true
			}
		}
		return false
	})
}
