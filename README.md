# AWS account info setup

在组织的管理账号里打开 CloudShell，执行：

```bash
curl -fsSL https://raw.githubusercontent.com/hikaru1120/aws-account-info/main/setup-management-account.sh | bash
```

这条命令创建权限集 `get-member-account-info` 和 IAM 用户 `account-info-sync`。同名的权限集或 IAM 用户已经存在时直接沿用，不重复创建。Identity Center 用户需要已经存在。脚本不包含访问密钥。权限集和用户不会被分配到组织管理账号本身。
