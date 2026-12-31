# S3Finder Roadmap

Lộ trình phát triển **S3Finder** — ứng dụng macOS native gắn bucket S3-compatible (Backblaze B2, Cloudflare R2, AWS S3, MinIO) trực tiếp vào sidebar của **Finder** thông qua `NSFileProviderReplicatedExtension`.

---

## Đã hoàn thành (MVP)

- **Phase 1 — `S3FinderCore` (Swift Package + Unit Tests)**
  - Custom AWS SigV4 signer (`CryptoKit`), XML parser, `S3Client` streaming (`HeadBucket`, `ListObjectsV2`, `HeadObject`, `GetObject`, `PutObject`, `CopyObject`, `DeleteObject`, `DeleteObjects`, Multipart Upload/Copy).
  - `MetadataStore` (SQLite WAL per-domain) ánh xạ UUID bất biến ↔ S3 key, tách riêng `contentVersion` và `metadataVersion`.
  - `FolderReconciler`, `ExclusionFilter` (lọc `.DS_Store`, `._*`, `.Spotlight-V100`, `.Trashes`...), `KeychainCredentialsStore`, `ProfileStore`.
- **Phase 2 — `S3Finder.xcodeproj` & Main SwiftUI App**
  - Project 2 targets (`S3Finder` + `S3FinderFileProvider`) ký với Developer Team, chia sẻ App Group & Keychain.
  - Quản lý nhiều bucket (preset B2 / R2 / S3 / MinIO), tự chuẩn hóa endpoint & nhận diện region, hướng dẫn lấy key theo từng provider, cảnh báo B2 Master Key, Test Connection, nút Open in Finder & Force Refresh.
- **Phase 3 — `S3FinderFileProvider` Extension**
  - Duyệt thư mục, tải on-demand (dataless + cache do macOS `fileproviderd` quản lý), upload streaming, tạo folder 0-byte, rename/move file & folder giữ nguyên UUID, xóa file & folder recursive (giữ lại implicit folder khi xóa file cuối), chặn file rác bằng `NSFileProviderError(.excludedFromSync)`, polling nền 60s.

---

## Kế hoạch cải thiện dần

### Phase 4 — Performance & Caching (Ưu tiên cao)
Mục tiêu: cảm giác duyệt Finder mượt như ổ local, upload/download file lớn nhanh và bền bỉ khi mạng chập chờn.

- [ ] **Stale-while-revalidate cho `FolderEnumerator`**: Khi folder đã có trong SQLite, trả ngay danh sách từ cache để Finder mở tức thì, đồng thời chạy `ListObjectsV2` ngầm và báo `workingSet` nếu có thay đổi.
- [ ] **Parallel Multipart Upload**: Upload song song 4–6 part (thay vì tuần tự từng part 16 MB) kèm giới hạn RAM chặt trong sandbox của extension.
- [ ] **Retry & Exponential Backoff**: Tự động thử lại cho các lỗi tạm thời (timeout, 429, 500/503, rớt mạng ngắn) cho cả upload/download/listing.
- [ ] **Cấu hình cache & polling**: Cho phép tùy chỉnh chu kỳ refresh nền (hoặc tắt polling cho bucket ít đổi để tiết kiệm Class C API calls trên B2/AWS).

### Phase 5 — UX & Finder Integration
Mục tiêu: trải nghiệm hằng ngày tiện lợi như Mountain Duck.

- [ ] **Menu Bar App (`MenuBarExtra`)**: Chạy gọn trên thanh menu, hiển thị danh sách bucket đang mount, mount/unmount nhanh, Force Refresh, mở nhanh trong Finder.
- [ ] **Launch at Login**: Tích hợp `SMAppService` để tự khởi động cùng macOS.
- [ ] **Copy Presigned URL / Public URL**:
  - Thêm hàm tạo SigV4 Presigned URL (chọn thời hạn 1h / 24h / 7 ngày) vào `S3FinderCore`.
  - Hỗ trợ cấu hình Custom Public Domain (rất hữu ích cho Cloudflare R2 / CDN).
  - Tích hợp action chuột phải trong Finder (qua `NSFileProviderService` / Finder Context Action) để copy link nhanh.
- [ ] **Thumbnails (`NSFileProviderThumbnailing`)**: Tạo và cache thumbnail gọn nhẹ cho ảnh/PDF mà không bắt buộc materialize toàn bộ file nặng.
- [ ] **Activity & Transfer Status**: Xem các file đang upload/download, tốc độ, và log lỗi gần nhất (hữu ích khi debug quyền/bucket).

### Phase 6 — Reliability & S3 Advanced
Mục tiêu: an toàn dữ liệu khi dùng nhiều máy và khai thác tốt hơn các tính năng đặc thù của S3.

- [ ] **Conflict Detection (`If-Match` / `baseVersion`)**: Trước khi ghi đè file trong `modifyItem`, kiểm tra ETag hiện tại trên remote; nếu đã thay đổi từ máy khác thì lưu bản conflict riêng thay vì ghi đè mất dữ liệu.
- [ ] **Kiểm thử Atomic Save với các app macOS**: Test & tinh chỉnh edge case khi sửa trực tiếp file bằng Preview, Pages, Word, VS Code, Obsidian trên ổ S3.
- [ ] **Xử lý S3 Versioning (đặc biệt trên Backblaze B2)**: Tùy chọn xóa hẳn phiên bản hay chỉ tạo delete marker; xem/khôi phục version cũ.
- [ ] **Storage Class & Encryption**: Cảnh báo khi mở object thuộc Glacier/Archive; hỗ trợ tùy chọn Server-Side Encryption (SSE-S3 / SSE-KMS).

### Phase 7 — Packaging & Distribution
Mục tiêu: build và phát hành bản Release chuẩn macOS ngoài App Store (theo chuẩn tương tự Commit+).

- [ ] **App Icon & Assets**: Hoàn thiện bộ icon macOS + biểu tượng sidebar Finder.
- [ ] **Release Scripts (`scripts/release/`)**:
  - `xcodebuild archive` + export với Developer ID Application.
  - Notarize & staple (`notarytool` + `stapler`).
  - Đóng gói `.dmg` và kiểm tra chữ ký (`codesign --verify --deep --strict`).
- [ ] **Auto-update (tùy chọn)**: Tích hợp Sparkle hoặc kiểm tra bản mới qua GitHub Releases.
