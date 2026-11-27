#!/bin/bash
set -Eeuo pipefail

PS_NAME="get-member-account-info"
IAM_USER="account-info-sync"
POLICY_NAME="account-info-sync"
WORK_DIR="/tmp/account-info-setup"
mkdir -p "$WORK_DIR"

command -v aws >/dev/null 2>&1 || { echo "ERROR: AWS CLI 不存在"; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "ERROR: jq 不存在"; exit 1; }

ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
CALLER_ARN=$(aws sts get-caller-identity --query Arn --output text)
PARTITION=$(echo "$CALLER_ARN" | cut -d: -f2)
DISCOVERY_REGION="${AWS_REGION:-${AWS_DEFAULT_REGION:-}}"
if [ -z "$DISCOVERY_REGION" ]; then
  DISCOVERY_REGION=$(aws configure get region 2>/dev/null || true)
fi
if [ -z "$DISCOVERY_REGION" ] || [ "$DISCOVERY_REGION" = "None" ]; then
  case "$PARTITION" in
    aws) DISCOVERY_REGION="us-east-1" ;;
    aws-cn) DISCOVERY_REGION="cn-north-1" ;;
    aws-us-gov) DISCOVERY_REGION="us-gov-west-1" ;;
    *) echo "ERROR: 无法确定查询区域"; exit 1 ;;
  esac
fi

MGMT_ID=$(aws organizations describe-organization --output json | jq -r '.Organization.MasterAccountId // .Organization.ManagementAccountId // empty')
if [ -z "$MGMT_ID" ] || [ "$MGMT_ID" = "null" ]; then
  echo "ERROR: 没有读到组织管理账号。"
  exit 1
fi
if [ "$ACCOUNT_ID" != "$MGMT_ID" ]; then
  echo "ERROR: 当前账号 $ACCOUNT_ID 不是组织管理账号 $MGMT_ID 。请在管理账号的 CloudShell 里执行。"
  exit 1
fi

echo "当前账号: $ACCOUNT_ID"
echo "组织管理账号: $MGMT_ID （禁止把权限集和用户分配到这个账号）"
echo "Partition: $PARTITION"
echo "正在查找 Identity Center..."

aws sso-admin list-instances \
  --region "$DISCOVERY_REGION" \
  --region-scope ALL_REGIONS \
  --output json > "$WORK_DIR/instances.json"

jq -e . "$WORK_DIR/instances.json" >/dev/null
jq --arg id "$ACCOUNT_ID" \
  '[.Instances[] | select(.OwnerAccountId == $id and .Status == "ACTIVE")]' \
  "$WORK_DIR/instances.json" > "$WORK_DIR/matched.json"

INSTANCE_COUNT=$(jq 'length' "$WORK_DIR/matched.json")
if [ "$INSTANCE_COUNT" -ne 1 ]; then
  echo "ERROR: 当前账号有 $INSTANCE_COUNT 个 ACTIVE Identity Center 实例，需要恰好一个。"
  jq . "$WORK_DIR/matched.json"
  exit 1
fi

INSTANCE_ARN=$(jq -r '.[0].InstanceArn' "$WORK_DIR/matched.json")
IC_REGION=$(jq -r '.[0].PrimaryRegion' "$WORK_DIR/matched.json")
IDENTITY_STORE_ID=$(jq -r '.[0].IdentityStoreId' "$WORK_DIR/matched.json")
if [ -z "$IC_REGION" ] || [ "$IC_REGION" = "null" ]; then
  echo "ERROR: 没有读到 Identity Center 主区域"
  exit 1
fi
echo "Identity Center: $INSTANCE_ARN"
echo "主区域: $IC_REGION"
echo "Identity Store: $IDENTITY_STORE_ID"

find_permission_set() {
  local token="" page arn name
  PS_ARN=""
  while true; do
    if [ -n "$token" ]; then
      page=$(aws sso-admin list-permission-sets \
        --instance-arn "$INSTANCE_ARN" \
        --region "$IC_REGION" \
        --no-paginate \
        --next-token "$token" \
        --output json)
    else
      page=$(aws sso-admin list-permission-sets \
        --instance-arn "$INSTANCE_ARN" \
        --region "$IC_REGION" \
        --no-paginate \
        --output json)
    fi
    while IFS= read -r arn; do
      [ -z "$arn" ] && continue
      name=$(aws sso-admin describe-permission-set \
        --instance-arn "$INSTANCE_ARN" \
        --permission-set-arn "$arn" \
        --region "$IC_REGION" \
        --query 'PermissionSet.Name' \
        --output text)
      if [ "$name" = "$PS_NAME" ]; then
        PS_ARN="$arn"
        return 0
      fi
    done < <(jq -r '.PermissionSets[]?' <<<"$page")
    token=$(jq -r '.NextToken // empty' <<<"$page")
    [ -z "$token" ] && return 0
  done
}

find_permission_set
if [ -n "$PS_ARN" ]; then
  echo "权限集已存在，不重复创建: $PS_ARN"
else
  set +e
  PS_ARN=$(aws sso-admin create-permission-set \
    --instance-arn "$INSTANCE_ARN" \
    --name "$PS_NAME" \
    --description "Read member account payment instruments" \
    --session-duration PT1H \
    --region "$IC_REGION" \
    --query 'PermissionSet.PermissionSetArn' \
    --output text 2>"$WORK_DIR/create-ps.err")
  create_ps_status=$?
  set -e
  if [ "$create_ps_status" -eq 0 ]; then
    echo "已创建权限集: $PS_ARN"
  elif grep -q -e ConflictException -e 'already exists' "$WORK_DIR/create-ps.err"; then
    find_permission_set
    if [ -z "$PS_ARN" ]; then
      echo "ERROR: 权限集名称已存在，但没有定位到它。"
      cat "$WORK_DIR/create-ps.err"
      exit 1
    fi
    echo "权限集已存在，不重复创建: $PS_ARN"
  else
    cat "$WORK_DIR/create-ps.err"
    exit 1
  fi
fi

cat > "$WORK_DIR/payment-policy.json" << 'EOF'
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": [
        "payments:ListPaymentInstruments",
        "payments:GetPaymentInstrument",
        "aws-portal:ViewPaymentMethods"
      ],
      "Resource": "*"
    }
  ]
}
EOF

aws sso-admin list-managed-policies-in-permission-set \
  --instance-arn "$INSTANCE_ARN" \
  --permission-set-arn "$PS_ARN" \
  --region "$IC_REGION" \
  --output json > "$WORK_DIR/managed-policies.json"
aws sso-admin list-customer-managed-policy-references-in-permission-set \
  --instance-arn "$INSTANCE_ARN" \
  --permission-set-arn "$PS_ARN" \
  --region "$IC_REGION" \
  --output json > "$WORK_DIR/customer-policies.json"

if [ "$(jq '.AttachedManagedPolicies | length' "$WORK_DIR/managed-policies.json")" -gt 0 ] ||
   [ "$(jq '.CustomerManagedPolicyReferences | length' "$WORK_DIR/customer-policies.json")" -gt 0 ]; then
  echo "ERROR: 权限集上还有托管策略。为避免把额外权限分配出去，停止执行。"
  exit 1
fi

aws sso-admin get-inline-policy-for-permission-set \
  --instance-arn "$INSTANCE_ARN" \
  --permission-set-arn "$PS_ARN" \
  --region "$IC_REGION" \
  --output json > "$WORK_DIR/inline.json"
CURRENT_INLINE=$(jq -r '.InlinePolicy // empty' "$WORK_DIR/inline.json")

if [ -n "$CURRENT_INLINE" ]; then
  printf '%s\n' "$CURRENT_INLINE" | jq -S . > "$WORK_DIR/current-normalized.json"
  jq -S . "$WORK_DIR/payment-policy.json" > "$WORK_DIR/desired-normalized.json"
  if ! cmp -s "$WORK_DIR/current-normalized.json" "$WORK_DIR/desired-normalized.json"; then
    echo "ERROR: 已有内联策略和付款方式只读策略不同。不覆盖，停止执行。"
    exit 1
  fi
  echo "付款方式只读策略已存在。"
else
  aws sso-admin list-accounts-for-provisioned-permission-set \
    --instance-arn "$INSTANCE_ARN" \
    --permission-set-arn "$PS_ARN" \
    --region "$IC_REGION" \
    --output json > "$WORK_DIR/provisioned.json"
  if [ "$(jq '(.AccountIds // []) | length' "$WORK_DIR/provisioned.json")" -gt 0 ]; then
    echo "ERROR: 权限集已经分配到账号，但没有目标内联策略。不改动已有部署，停止执行。"
    exit 1
  fi
  aws sso-admin put-inline-policy-to-permission-set \
    --instance-arn "$INSTANCE_ARN" \
    --permission-set-arn "$PS_ARN" \
    --inline-policy "file://$WORK_DIR/payment-policy.json" \
    --region "$IC_REGION"
  echo "已写入付款方式只读策略。"
fi

aws sso-admin update-permission-set \
  --instance-arn "$INSTANCE_ARN" \
  --permission-set-arn "$PS_ARN" \
  --session-duration PT1H \
  --region "$IC_REGION"

aws sso-admin tag-resource \
  --instance-arn "$INSTANCE_ARN" \
  --resource-arn "$PS_ARN" \
  --tags Key=aws-account-info,Value=assignable \
  --region "$IC_REGION"
echo "已标记 aws-account-info=assignable，会话时长为 1 小时。"

if aws iam get-user --user-name "$IAM_USER" >/dev/null 2>&1; then
  echo "IAM 用户已存在，不重复创建: $IAM_USER"
else
  set +e
  aws iam create-user --user-name "$IAM_USER" >/dev/null 2>"$WORK_DIR/create-user.err"
  create_user_status=$?
  set -e
  if [ "$create_user_status" -eq 0 ]; then
    echo "已创建 IAM 用户: $IAM_USER"
  elif grep -q EntityAlreadyExists "$WORK_DIR/create-user.err"; then
    echo "IAM 用户已存在，不重复创建: $IAM_USER"
  else
    cat "$WORK_DIR/create-user.err"
    exit 1
  fi
fi

aws iam list-user-policies --user-name "$IAM_USER" --output json > "$WORK_DIR/user-policies.json"
aws iam list-attached-user-policies --user-name "$IAM_USER" --output json > "$WORK_DIR/attached-policies.json"
aws iam list-groups-for-user --user-name "$IAM_USER" --output json > "$WORK_DIR/user-groups.json"
OTHER_POLICIES=$(jq --arg p "$POLICY_NAME" '[.PolicyNames[] | select(. != $p)] | length' "$WORK_DIR/user-policies.json")
ATTACHED_COUNT=$(jq '.AttachedPolicies | length' "$WORK_DIR/attached-policies.json")
GROUP_COUNT=$(jq '.Groups | length' "$WORK_DIR/user-groups.json")
if [ "$OTHER_POLICIES" -gt 0 ] || [ "$ATTACHED_COUNT" -gt 0 ] || [ "$GROUP_COUNT" -gt 0 ]; then
  echo "ERROR: 这个 IAM 用户还有其他内联策略、托管策略或用户组。先人工检查，避免带上额外权限。"
  exit 1
fi

INSTANCE_RESOURCE="arn:${PARTITION}:sso:::instance/${INSTANCE_ARN##*/}"
jq -n \
  --arg ps "arn:${PARTITION}:sso:::permissionSet/*/*" \
  --arg instance "$INSTANCE_RESOURCE" \
  --arg accounts "arn:${PARTITION}:sso:::account/*" \
  --arg payer "arn:${PARTITION}:sso:::account/${MGMT_ID}" \
  '{
    Version: "2012-10-17",
    Statement: [
      {
        Effect: "Allow",
        Action: ["organizations:ListAccounts", "organizations:DescribeAccount"],
        Resource: "*"
      },
      {
        Effect: "Allow",
        Action: [
          "sso:ListInstances",
          "sso:ListPermissionSets",
          "sso:DescribePermissionSet",
          "sso:GetPermissionSet",
          "sso:GetInlinePolicyForPermissionSet",
          "sso:ListManagedPoliciesInPermissionSet",
          "sso:ListCustomerManagedPolicyReferencesInPermissionSet",
          "sso:ListAccountAssignments",
          "sso:ListProfileAssociations",
          "sso:DescribeAccountAssignmentCreationStatus",
          "identitystore:GetUserId",
          "sso-directory:GetUserId"
        ],
        Resource: "*"
      },
      {
        Effect: "Allow",
        Action: "sso:CreateAccountAssignment",
        Resource: $ps,
        Condition: {StringEquals: {"aws:ResourceTag/aws-account-info": "assignable"}}
      },
      {
        Effect: "Allow",
        Action: "sso:CreateAccountAssignment",
        Resource: [$instance, $accounts]
      },
      {
        Effect: "Deny",
        Action: [
          "sso:CreateAccountAssignment",
          "sso:ProvisionPermissionSet"
        ],
        Resource: $payer
      },
      {
        Effect: "Allow",
        Action: [
          "sso:AssociateProfile",
          "sso:CreateApplicationInstance",
          "sso:CreateProfile",
          "sso:CreateTrust",
          "sso:GetApplicationInstance",
          "sso:GetProfile",
          "sso:GetTrust",
          "sso:UpdateProfile",
          "sso:UpdateTrust"
        ],
        Resource: "*"
      },
      {
        Effect: "Deny",
        Action: [
          "sso:CreatePermissionSet",
          "sso:DeletePermissionSet",
          "sso:UpdatePermissionSet",
          "sso:PutInlinePolicyToPermissionSet",
          "sso:DeleteInlinePolicyFromPermissionSet",
          "sso:AttachManagedPolicyToPermissionSet",
          "sso:DetachManagedPolicyFromPermissionSet",
          "sso:AttachCustomerManagedPolicyReferenceToPermissionSet",
          "sso:DetachCustomerManagedPolicyReferenceFromPermissionSet",
          "sso:PutPermissionsBoundaryToPermissionSet",
          "sso:DeletePermissionsBoundaryFromPermissionSet",
          "sso:TagResource",
          "sso:UntagResource",
          "sso:ProvisionPermissionSet",
          "sso:DeleteAccountAssignment"
        ],
        Resource: "*"
      }
    ]
  }' > "$WORK_DIR/account-info-sync-policy.json"

jq -e --arg payer "arn:${PARTITION}:sso:::account/${MGMT_ID}" '
  .Version == "2012-10-17"
  and any(.Statement[]; .Condition.StringEquals["aws:ResourceTag/aws-account-info"] == "assignable")
  and any(.Statement[];
    .Effect == "Deny"
    and .Resource == $payer
    and ((.Action | if type == "array" then . else [.] end) | index("sso:CreateAccountAssignment"))
    and ((.Action | if type == "array" then . else [.] end) | index("sso:ProvisionPermissionSet"))
  )
' "$WORK_DIR/account-info-sync-policy.json" >/dev/null

POLICY_SIZE=$(wc -c < "$WORK_DIR/account-info-sync-policy.json" | tr -d ' ')
if [ "$POLICY_SIZE" -gt 6144 ]; then
  echo "ERROR: IAM 策略有 $POLICY_SIZE 字符，超过 6144。"
  exit 1
fi

aws iam put-user-policy \
  --user-name "$IAM_USER" \
  --policy-name "$POLICY_NAME" \
  --policy-document "file://$WORK_DIR/account-info-sync-policy.json"
echo "IAM 策略已写入。"

aws iam list-access-keys --user-name "$IAM_USER" --output json > "$WORK_DIR/access-keys.json"
KEY_COUNT=$(jq '.AccessKeyMetadata | length' "$WORK_DIR/access-keys.json")
if [ "$KEY_COUNT" -eq 0 ]; then
  echo "新建访问密钥。SecretAccessKey 只显示这一次，不要发到对话里。"
  aws iam create-access-key --user-name "$IAM_USER"
elif [ "$KEY_COUNT" -eq 1 ]; then
  echo "已有一把访问密钥，不再创建。"
  jq -r '.AccessKeyMetadata[] | "AccessKeyId: \(.AccessKeyId), Status: \(.Status)"' "$WORK_DIR/access-keys.json"
else
  echo "ERROR: 已有两把访问密钥。先人工处理后再执行。"
  exit 1
fi

echo "完成。账号 $ACCOUNT_ID ，区域 $IC_REGION ，权限集 $PS_ARN ，用户 $IAM_USER"
