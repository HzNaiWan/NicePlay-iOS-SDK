import Foundation

/// 把购买凭据提交给服务器校验失败后，这笔购买接下来怎么办。规则见接口文档 /pay/verify。
public enum NPPurchaseRules {
    public enum Next {
        /// 保留交易（不 finish），之后（下次启动、登录、回到前台）再提交
        case retryLater
        /// 凭据无效或商品对不上，结束这笔交易，不再提交
        case giveUp
    }

    public static func afterVerifyFailure(_ error: NPError) -> Next {
        error.code == NPErrorCode.serverPurchaseInvalid || error.code == NPErrorCode.serverProductMismatch ? .giveUp : .retryLater
    }
}
