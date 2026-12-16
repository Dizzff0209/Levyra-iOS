# Levyra trên iPhone

Target SwiftUI cho iOS 16 trở lên, dùng danh mục YouTube Music và kết nối trực tiếp từ iPhone. Có thể tìm bài theo tên hoặc nghệ sĩ, mở bài trên trang khám phá và bật **Tự phát bài tương tự** để nối hàng đợi từ Song Radio của bài đã chọn. Ứng dụng dùng AVPlayer, có điều khiển trên màn hình khóa và đã khai báo chế độ phát nền.

Ứng dụng dùng phiên khách để tìm và phát các bài có luồng phát công khai. Trình phát ưu tiên luồng AAC/M4A khả dụng có bitrate cao nhất trong các định dạng tương thích được kiểm tra. Khả năng phát từng bài tùy vào khu vực và luồng YouTube cung cấp.

## Chạy trên iPhone

1. Trên máy Mac có Xcode 16 trở lên, mở `Levyra.xcodeproj`.
2. Trong **Signing & Capabilities** của target **Levyra**, chọn Team và bật **Automatically manage signing**. Nếu Xcode báo trùng Bundle Identifier, đặt một ID riêng.
3. Chọn iPhone đã kết nối làm thiết bị chạy và bấm **Run**. Có thể dùng Apple Account cá nhân để thử trên thiết bị của mình. Quyền ký của Personal Team phải được làm mới định kỳ.

Nếu muốn xuất IPA ký sẵn để cài trên thiết bị đã đăng ký, chọn **Product → Archive**, sau đó **Distribute App → Release Testing** hoặc **Debugging → Export**. Cách phân phối này dùng Apple Developer Program. Giá trị signing và provisioning profile do người build cung cấp trong Xcode.

## Build qua GitHub Actions và cài bằng Sideloadly

1. Đưa thư mục `ios/` và tệp `.github/workflows/ios-ipa.yml` vào nhánh mặc định của repo GitHub của bạn.
2. Mở **Actions → Build iOS IPA for Sideloadly → Run workflow**. Job chạy trên macOS, kiểm tra hàng đợi, build cho iPhone thật và đóng gói IPA chưa ký.
3. Khi job thành công, tải artifact **Levyra-iOS-Sideloadly** và giải nén để lấy `Levyra-unsigned.ipa`.
4. Mở [Sideloadly](https://sideloadly.io/) trên Windows, cắm iPhone và chọn thiết bị, kéo IPA vào ứng dụng rồi bấm **Start**. Apple Account được nhập trực tiếp trong Sideloadly. Khi iPhone yêu cầu, bật **Developer Mode** trong **Cài đặt → Quyền riêng tư & Bảo mật**.

Apple Account miễn phí ký được bản cài để dùng cá nhân trong 7 ngày. Dùng **Automatic Refresh** hoặc ký lại trước khi hết hạn. Workflow không dùng thông tin đăng nhập hay chứng chỉ Apple.

## Kiểm tra trên Mac

Từ thư mục `ios`, kiểm tra build mà không cần ký và chạy kiểm tra danh mục cùng hàng đợi:

```bash
xcodebuild -project Levyra.xcodeproj -scheme Levyra -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build
swiftc Levyra/CatalogTrack.swift Levyra/YouTubeMusicMetadata.swift Levyra/HallReverb.swift Tests/main.swift -o /tmp/levyra-ios-tests && /tmp/levyra-ios-tests
```

Trên iPhone, tìm một bài công khai, phát bài và mở **Hàng đợi**. Kiểm tra Next khi Radio đang tìm bài, chuyển sang một bài khác rồi kiểm tra lại hàng đợi, và khóa màn hình để kiểm tra phát nền cùng các nút điều khiển.
