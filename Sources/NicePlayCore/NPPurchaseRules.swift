import Foundation

/// 把购买凭据提交给服务器校验失败后，这笔购买接下来怎么办。规则见接口文档 /pay/verify。
public enum NPPurchaseRules {
    /// 只有同一会话下有效的苹果已支付订单，才能触发成功事件或结束 StoreKit 交易。
    public static func validateSettlement(_ order: NPOrder, expectedOrderId: String?) throws {
        guard order.isPaid, order.payChannel == NPPayChannel.apple, !order.orderId.isEmpty,
              !order.productCode.isEmpty, expectedOrderId == nil || order.orderId == expectedOrderId else {
            throw NPError(NPErrorCode.badResponse, "Invalid App Store settlement response")
        }
    }

    public enum Next {
        /// 保留交易（不 finish），之后（下次启动、登录、回到前台）再提交
        case retryLater
        /// 凭据无效或商品对不上。记入本地拒绝记录，停止自动重试，不确认发货。
        case giveUp
    }

    public static func afterVerifyFailure(_ error: NPError) -> Next {
        error.code == NPErrorCode.serverPurchaseInvalid || error.code == NPErrorCode.serverProductMismatch ? .giveUp : .retryLater
    }
}
