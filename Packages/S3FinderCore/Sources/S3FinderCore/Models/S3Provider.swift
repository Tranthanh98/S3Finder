import Foundation

public enum S3AddressingStyle: String, Codable, CaseIterable, Hashable, Sendable {
    case pathStyle
    case virtualHosted

    public var displayName: String {
        switch self {
        case .pathStyle: "Path-style (/bucket/key)"
        case .virtualHosted: "Virtual-hosted (bucket.host/key)"
        }
    }
}

public enum S3Provider: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case backblazeB2
    case cloudflareR2
    case awsS3
    case minioCustom

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .backblazeB2: "Backblaze B2"
        case .cloudflareR2: "Cloudflare R2"
        case .awsS3: "AWS S3"
        case .minioCustom: "MinIO / Custom S3"
        }
    }

    public var defaultRegion: String {
        switch self {
        case .backblazeB2: "us-west-004"
        case .cloudflareR2: "auto"
        case .awsS3: "us-east-1"
        case .minioCustom: "us-east-1"
        }
    }

    public var defaultAddressingStyle: S3AddressingStyle {
        switch self {
        case .backblazeB2, .cloudflareR2, .minioCustom:
            return .pathStyle
        case .awsS3:
            return .virtualHosted
        }
    }

    public var endpointPlaceholder: String {
        switch self {
        case .backblazeB2: "https://s3.us-west-004.backblazeb2.com"
        case .cloudflareR2: "https://<account-id>.r2.cloudflarestorage.com"
        case .awsS3: "https://s3.us-east-1.amazonaws.com"
        case .minioCustom: "https://s3.example.com"
        }
    }

    public var helperText: String {
        switch self {
        case .backblazeB2:
            "Use the S3-compatible endpoint from your B2 bucket details and an Application Key."
        case .cloudflareR2:
            "Use your R2 S3 API endpoint with region 'auto' and an R2 API Token."
        case .awsS3:
            "Use the regional S3 endpoint matching your bucket's AWS region."
        case .minioCustom:
            "Works with MinIO, Garage, Ceph RGW, Wasabi, DigitalOcean Spaces, and other S3-compatible servers."
        }
    }

    // MARK: - Credential help

    /// Page where the user creates the access key / secret key.
    public var credentialsConsoleURL: URL? {
        switch self {
        case .backblazeB2: URL(string: "https://secure.backblaze.com/app_keys.htm")
        case .cloudflareR2: URL(string: "https://dash.cloudflare.com/?to=/:account/r2/api-tokens")
        case .awsS3: URL(string: "https://console.aws.amazon.com/iam/home#/security_credentials")
        case .minioCustom: nil // self-hosted: the console lives on the user's own server
        }
    }

    public var credentialsConsoleTitle: String {
        switch self {
        case .backblazeB2: "Open B2 App Keys"
        case .cloudflareR2: "Open R2 API Tokens"
        case .awsS3: "Open AWS IAM Credentials"
        case .minioCustom: "MinIO access keys"
        }
    }

    public var credentialsDocsURL: URL {
        switch self {
        case .backblazeB2: URL(string: "https://www.backblaze.com/docs/cloud-storage-create-and-manage-app-keys")!
        case .cloudflareR2: URL(string: "https://developers.cloudflare.com/r2/api/tokens/")!
        case .awsS3: URL(string: "https://docs.aws.amazon.com/IAM/latest/UserGuide/id_credentials_access-keys.html")!
        case .minioCustom: URL(string: "https://min.io/docs/minio/linux/administration/identity-access-management/minio-user-management.html")!
        }
    }

    /// Short, provider-specific steps shown next to the credential fields.
    public var credentialsSteps: [String] {
        switch self {
        case .backblazeB2:
            [
                "Open App Keys and click “Add a New Application Key”.",
                "Allow access to your bucket, type Read and Write, and tick “listAllBucketNames”.",
                "Copy keyID → Access key ID and applicationKey → Secret access key (shown only once).",
                "Do NOT use the Master Application Key — B2’s S3 API rejects it."
            ]
        case .cloudflareR2:
            [
                "In R2 → Manage API Tokens, click “Create API token”.",
                "Choose “Admin Read & Write” if you want Mount all buckets / Fetch Buckets, or “Object Read & Write” for a single bucket.",
                "Copy Access Key ID and Secret Access Key (shown only once).",
                "The endpoint is https://<account-id>.r2.cloudflarestorage.com (shown on the same page)."
            ]
        case .awsS3:
            [
                "Create an IAM user with S3 permissions, then Security credentials → Create access key.",
                "Copy Access key ID and Secret access key (shown only once).",
                "Avoid root-account keys."
            ]
        case .minioCustom:
            [
                "In your MinIO Console go to Access Keys → Create Access Key.",
                "Copy Access Key and Secret Key into the fields below.",
                "Use your server’s S3 API URL as the endpoint (not the Console URL)."
            ]
        }
    }

    /// Warns about common credential mistakes before the user even tests the connection.
    public func credentialWarning(accessKeyId: String) -> String? {
        let key = accessKeyId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return nil }
        switch self {
        case .backblazeB2:
            // Master keys use the 12-char account ID as keyID; app keys are ~25 chars.
            if key.count <= 14 {
                return "This looks like a B2 Master Application Key (short keyID). B2’s S3 API does not accept it — create a new Application Key."
            }
        case .awsS3:
            if key.hasPrefix("ASIA") == false, key.hasPrefix("AKIA") == false, key.count < 16 {
                return "AWS access key IDs normally start with AKIA… and are 20 characters long."
            }
        default:
            break
        }
        return nil
    }

    /// Extra guidance appended to authentication / permission errors.
    public func troubleshootingHint(for error: S3Error) -> String? {
        switch error {
        case .accessDenied, .authenticationFailed:
            switch self {
            case .backblazeB2:
                return "On B2 this usually means a Master Application Key, a key restricted to another bucket, or a wrong region/endpoint. Create a new Application Key for this bucket."
            case .cloudflareR2:
                return "On Cloudflare R2, “Mount all buckets” and “Fetch Buckets” require an “Admin Read & Write” (or “Admin Read Only”) token — “Object Read & Write” cannot call ListBuckets. For a single bucket, check the bucket name and account ID endpoint."
            case .awsS3:
                return "Check the IAM user has s3:ListBucket/GetObject/PutObject on this bucket and the region matches."
            case .minioCustom:
                return "Check the access key policy and that the endpoint is the S3 API URL, not the Console."
            }
        default:
            return nil
        }
    }

    /// Best-effort region inference when the user pastes an endpoint URL.
    public func inferRegion(from endpointString: String) -> String? {
        guard let url = S3Profile.normalizeEndpoint(endpointString), let host = url.host?.lowercased() else {
            return nil
        }

        switch self {
        case .cloudflareR2:
            return "auto"
        case .backblazeB2:
            // s3.us-west-004.backblazeb2.com
            let parts = host.split(separator: ".")
            if parts.count >= 4, parts[0] == "s3", parts[2] == "backblazeb2" {
                return String(parts[1])
            }
            return nil
        case .awsS3:
            // s3.ap-southeast-1.amazonaws.com or s3-us-west-2.amazonaws.com
            let parts = host.split(separator: ".")
            if parts.count >= 4, parts[0] == "s3", parts[2] == "amazonaws" {
                return String(parts[1])
            }
            if parts.count >= 3, parts[0].hasPrefix("s3-"), parts[1] == "amazonaws" {
                return String(parts[0].dropFirst(3))
            }
            return nil
        case .minioCustom:
            return nil
        }
    }
}
