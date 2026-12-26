import SwiftUI
import UIKit

// 与天气页相同的用户背景图（Documents/background.jpg）。
// 每次出现时重新读取文件，设置页更换/恢复背景后切回来即生效。
struct AppBackgroundView: View {
    @State private var image: UIImage? = BackgroundStore.load()

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(minWidth: 0, maxWidth: .infinity,
                           minHeight: 0, maxHeight: .infinity)
                    .clipped()
                    .overlay(Color.black.opacity(0.45))
            } else {
                Color.black
            }
        }
        .ignoresSafeArea()
        .onAppear {
            image = BackgroundStore.load()
        }
    }
}
