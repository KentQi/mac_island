// 正式构建由 build.sh 生成并注入同一符号；源码检查时保留 nil 回退到 Info.plist。
#if !HELPER_HASHES_EMBEDDED
enum BundledHelperTrust {
    static let scriptSHA256: String? = nil
    static let dylibSHA256: String? = nil
}
#endif
