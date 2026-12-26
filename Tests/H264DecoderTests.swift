//
//  H264DecoderTests
//
//  Copyright © 2026 Unpxre (GitHub: UnpxreTW)
//  Licensed under the Apache License 2.0. See LICENSE for details.
//
//  SPDX-License-Identifier: Apache-2.0

#if !os(watchOS)

import CoreMedia
import Foundation
import H264Decoder
import Testing

/// 組出單一 NAL 的 Annex-B 位元流：4 位元組 start code 接 NAL 內容。
private func annexBStream(of nals: [[UInt8]]) -> Data {
	var stream: Data = .init()
	for nal in nals {
		stream.append(contentsOf: [0x00, 0x00, 0x00, 0x01])
		stream.append(contentsOf: nal)
	}
	return stream
}

/// 產生指定填充值的非 IDR 切片 NAL（type 1）；內容無連續零、不會被誤判成 start code。
private func sliceNAL(filledWith byte: UInt8, payloadCount: Int) -> [UInt8] {
	var nal: [UInt8] = [0x61]
	nal.append(contentsOf: [UInt8](repeating: byte, count: payloadCount))
	return nal
}

/// 從解碼輸出影格取出 `CMSampleBuffer`（`.sampleBuffer` 模式）；非該 case 回 nil。
private func cmSampleBuffer(from frame: DecodedFrame) -> CMSampleBuffer? {
	guard case let .sampleBuffer(buffer) = frame else { return nil }
	return buffer
}

/// 以指定長度的起始碼（3 或 4 位元組）組出 Annex-B 位元流，兩個陣列逐項對應。
private func annexBStream(of NALs: [[UInt8]], startCodeLengths: [Int]) -> Data {
	var stream: Data = .init()
	for (NAL, length): ([UInt8], Int) in zip(NALs, startCodeLengths) {
		stream.append(contentsOf: [UInt8](repeating: 0x00, count: length - 1))
		stream.append(0x01)
		stream.append(contentsOf: NAL)
	}
	return stream
}

/// 在位元流前後各墊幾個位元組再切出來，得到 `startIndex` 不為 0 的 `Data`。
private func slice(of stream: Data, offset: Int) -> Data {
	var buffer: Data = .init(repeating: 0xFF, count: offset)
	buffer.append(stream)
	buffer.append(contentsOf: [0xFF, 0xFF])
	return buffer[offset ..< offset + stream.count]
}

/// 餵入一段資料後釋放解碼器，回傳串流裡留下的樣本。
/// 解碼器釋放會結束串流，所以沒有任何輸出時也不會卡住。
/// 串流只保留最新一格，所以最多回傳一個樣本；較早送出的樣本不在結果內。
private func deliveredBuffers(for data: Data) async -> [CMSampleBuffer] {
	let stream: AsyncStream<DecodedFrame>
	do {
		let decoder: H264Decoder = .init(to: .CMSampleBuffer)
		stream = decoder.frames
		await decoder.enqueue(data)
	}
	var buffers: [CMSampleBuffer] = []
	for await frame: DecodedFrame in stream {
		if let buffer: CMSampleBuffer = cmSampleBuffer(from: frame) { buffers.append(buffer) }
	}
	return buffers
}

/// 讀回樣本緩衝的全部位元組。
private func bytes(of buffer: CMSampleBuffer) throws -> [UInt8] {
	let dataBuffer: CMBlockBuffer = try #require(CMSampleBufferGetDataBuffer(buffer))
	var readBack: [UInt8] = .init(repeating: 0, count: CMBlockBufferGetDataLength(dataBuffer))
	// note: CMBlockBufferCopyDataBytes 是 C 函式、非型別，顯式標註型別以防 SwiftFormat propertyTypes 誤判重寫成不存在型別。
	let status: OSStatus = CMBlockBufferCopyDataBytes(
		dataBuffer,
		atOffset: 0,
		dataLength: readBack.count,
		destination: &readBack
	)
	try #require(status == kCMBlockBufferNoErr)
	return readBack
}

/// 讀回 format description 內的參數集；索引 0 為 SPS、1 為 PPS。
private func parameterSet(at index: Int, of buffer: CMSampleBuffer) throws -> [UInt8] {
	let description: CMFormatDescription = try #require(CMSampleBufferGetFormatDescription(buffer))
	var pointer: UnsafePointer<UInt8>?
	var size: Int = 0
	// note: CMVideoFormatDescriptionGetH264ParameterSetAtIndex 是 C 函式、非型別，顯式標註型別以防 SwiftFormat propertyTypes 誤判重寫成不存在型別。
	let status: OSStatus = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
		description,
		parameterSetIndex: index,
		parameterSetPointerOut: &pointer,
		parameterSetSizeOut: &size,
		parameterSetCountOut: nil,
		nalUnitHeaderLengthOut: nil
	)
	try #require(status == noErr)
	return [UInt8](UnsafeBufferPointer(start: pointer, count: size))
}

/// NAL 前面加上 4 位元組大端序長度，即輸出樣本應有的內容。
private func lengthPrefixed(_ NAL: [UInt8]) -> [UInt8] {
	let count: Int = NAL.count
	return [UInt8(count >> 24 & 0xFF), UInt8(count >> 16 & 0xFF), UInt8(count >> 8 & 0xFF), UInt8(count & 0xFF)] + NAL
}

private final class H264DecoderTests {

	/// 解碼器輸出的 `CMSampleBuffer` 底層資料必須是自持的複本：
	/// 來源封包記憶體釋放並被之後的配置重複使用後，先前輸出的內容不得跟著改變。
	@Test
	func `delivered sample buffer keeps bytes after source packet memory is reused`() async throws {
		let decoder: H264Decoder = .init(to: .CMSampleBuffer)
		var frames = decoder.frames.makeAsyncIterator()
		let firstNAL = sliceNAL(filledWith: 0x11, payloadCount: 4096)
		await decoder.enqueue(annexBStream(of: [firstNAL]))
		let frame = try #require(await frames.next())
		let buffer = try #require(cmSampleBuffer(from: frame))
		let dataBuffer = try #require(CMSampleBufferGetDataBuffer(buffer))
		// 在讀回前先解一個同尺寸封包、並大量配置同尺寸陣列，促使第一個封包釋放後的記憶體被重複使用。
		await decoder.enqueue(annexBStream(of: [sliceNAL(filledWith: 0x22, payloadCount: 4096)]))
		let churn: [[UInt8]] = (0 ..< 64).map { _ in [UInt8](repeating: 0xAA, count: firstNAL.count + 4) }
		var readBack: [UInt8] = .init(repeating: 0, count: firstNAL.count + 4)
		let status: OSStatus = CMBlockBufferCopyDataBytes(
			dataBuffer, atOffset: 0, dataLength: readBack.count, destination: &readBack
		)
		#expect(status == kCMBlockBufferNoErr)
		var expected: [UInt8] = withUnsafeBytes(of: UInt32(firstNAL.count).bigEndian, Array.init)
		expected.append(contentsOf: firstNAL)
		#expect(readBack == expected, "輸出緩衝的內容不得因來源封包記憶體被重用而變動")
		withExtendedLifetime(churn) {}
		withExtendedLifetime(decoder) {}
	}

	/// 尚未收到 SPS / PPS 前的 IDR 封包應被安全丟棄、不吐出影格也不 crash。
	/// 解碼器釋放後 `deinit` 會結束串流，故耗盡串流可安全計數而不阻塞。
	@Test
	func `idr packet before parameter sets is dropped`() async {
		let stream: AsyncStream<DecodedFrame>
		do {
			let decoder: H264Decoder = .init(to: .CMSampleBuffer)
			stream = decoder.frames
			var idr: [UInt8] = [0x65]
			idr.append(contentsOf: [UInt8](repeating: 0x33, count: 32))
			await decoder.enqueue(annexBStream(of: [idr]))
		}
		var count = 0
		for await _ in stream {
			count += 1
		}
		#expect(count == 0)
	}

	/// SPS + PPS 後的 IDR 應建立 format description 並隨樣本緩衝輸出。
	@Test
	func `idr packet after parameter sets carries format description`() async throws {
		let decoder: H264Decoder = .init(to: .CMSampleBuffer)
		var frames = decoder.frames.makeAsyncIterator()
		let sps: [UInt8] = [0x67, 0x42, 0x00, 0x0A, 0xF8, 0x41, 0xA2]
		let pps: [UInt8] = [0x68, 0xCE, 0x38, 0x80]
		var idr: [UInt8] = [0x65]
		idr.append(contentsOf: [UInt8](repeating: 0x33, count: 32))
		await decoder.enqueue(annexBStream(of: [sps, pps, idr]))
		let frame = try #require(await frames.next())
		let buffer = try #require(cmSampleBuffer(from: frame))
		#expect(CMSampleBufferGetFormatDescription(buffer) != nil)
		withExtendedLifetime(decoder) {}
	}

	/// `enqueue` 是 actor-isolated 且內部無 `await` 中斷點，單次呼叫餵入的多個 NAL
	/// 會在消費端開始拉取前一次處理完畢並依序 `yield`；`frames` 的 `.bufferingNewest(1)`
	/// 政策此時只留得住最新一格，較舊的格會被捨棄——這是低延遲 live-view 定位的預期行為，
	/// 而非漏 yield 的 bug。
	@Test
	func `burst of frames within one enqueue call keeps only the newest`() async throws {
		let decoder: H264Decoder = .init(to: .CMSampleBuffer)
		var frames = decoder.frames.makeAsyncIterator()
		let sps: [UInt8] = [0x67, 0x42, 0x00, 0x0A, 0xF8, 0x41, 0xA2]
		let pps: [UInt8] = [0x68, 0xCE, 0x38, 0x80]
		var idr: [UInt8] = [0x65]
		idr.append(contentsOf: [UInt8](repeating: 0x11, count: 16))
		let pSlice = sliceNAL(filledWith: 0x22, payloadCount: 16)
		await decoder.enqueue(annexBStream(of: [sps, pps, idr, pSlice]))
		let frame = try #require(await frames.next())
		let buffer = try #require(cmSampleBuffer(from: frame))
		let dataBuffer = try #require(CMSampleBufferGetDataBuffer(buffer))
		var readBack: [UInt8] = .init(repeating: 0, count: CMBlockBufferGetDataLength(dataBuffer))
		// note: CMBlockBufferCopyDataBytes 是 C 函式、非型別，顯式標註型別以防 SwiftFormat propertyTypes 誤判重寫成不存在型別。
		let status: OSStatus = CMBlockBufferCopyDataBytes(
			dataBuffer, atOffset: 0, dataLength: readBack.count, destination: &readBack
		)
		#expect(status == kCMBlockBufferNoErr)
		#expect(readBack.last == 0x22, "burst 中較舊的 IDR 影格應被 bufferingNewest(1) 捨棄，僅留最新的 P-slice")
		withExtendedLifetime(decoder) {}
	}

	/// 短於 start code 長度的資料構不成任何封包，`enqueue` 需安全忽略、不 crash 也不吐格。
	@Test
	func `enqueue with data shorter than start code is a no-op`() async {
		let stream: AsyncStream<DecodedFrame>
		do {
			let decoder: H264Decoder = .init(to: .CMSampleBuffer)
			stream = decoder.frames
			await decoder.enqueue(Data([0x00, 0x00, 0x00]))
		}
		var count = 0
		for await _ in stream {
			count += 1
		}
		#expect(count == 0)
	}

	/// 收到第二輪 SPS/PPS 後的 IDR 仍需重新產生 format description，而非沿用前一輪的殘留狀態
	/// （`createFormatDescription()` 每次呼叫皆重置 `formatDescription`）。兩輪刻意使用同一組
	/// 已知可解析的 SPS/PPS bytes，避免手改參數位元組落到不可解析內容、讓測試失去確定性。
	@Test
	func `format description is regenerated for a second parameter set burst`() async throws {
		let decoder: H264Decoder = .init(to: .CMSampleBuffer)
		var frames = decoder.frames.makeAsyncIterator()
		let sps: [UInt8] = [0x67, 0x42, 0x00, 0x0A, 0xF8, 0x41, 0xA2]
		let pps: [UInt8] = [0x68, 0xCE, 0x38, 0x80]
		for fill: UInt8 in [0x33, 0x44] {
			var idr: [UInt8] = [0x65]
			idr.append(contentsOf: [UInt8](repeating: fill, count: 32))
			await decoder.enqueue(annexBStream(of: [sps, pps, idr]))
			let frame = try #require(await frames.next())
			let buffer = try #require(cmSampleBuffer(from: frame))
			#expect(CMSampleBufferGetFormatDescription(buffer) != nil)
		}
		withExtendedLifetime(decoder) {}
	}

	/// `.CVPixelBuffer` 模式下解碼器提前釋放：工作階段的作廢（`DecompressionSessionBox` deinit）
	/// 與串流 `finish()` 需可安全共存，不因已捕獲 continuation 而非 `self` 的 in-flight
	/// VideoToolbox 回呼觸碰已釋放工作階段而 crash（`H264Decoder.deinit` 的 doc comment
	/// 說明了此處的排序考量）。
	@Test
	func `decoder release in CVPixelBuffer mode does not crash session teardown`() async {
		let stream: AsyncStream<DecodedFrame>
		do {
			let decoder: H264Decoder = .init(to: .CVPixelBuffer)
			stream = decoder.frames
			let sps: [UInt8] = [0x67, 0x42, 0x00, 0x0A, 0xF8, 0x41, 0xA2]
			let pps: [UInt8] = [0x68, 0xCE, 0x38, 0x80]
			var idr: [UInt8] = [0x65]
			idr.append(contentsOf: [UInt8](repeating: 0x33, count: 32))
			await decoder.enqueue(annexBStream(of: [sps, pps, idr]))
			// decoder 在此離開作用域釋放：session box 隨之釋放並作廢 VTDecompressionSession。
		}
		var count = 0
		for await _ in stream {
			count += 1
		}
		#expect(count >= 0)
	}

	/// 起始碼為 3 位元組、4 位元組或混用時，每個 NAL 都要切在正確的位置：
	/// 參數集與影格內容各自等於餵入的 NAL，不多帶下一個起始碼的位元組。
	@Test(arguments: [[4, 4, 4], [3, 3, 3], [4, 3, 3], [3, 4, 3], [3, 3, 4], [4, 3, 4]])
	func `start codes of either length split into exact nal units`(startCodeLengths: [Int]) async throws {
		let SPS: [UInt8] = [0x67, 0x42, 0x00, 0x0A, 0xF8, 0x41, 0xA2]
		let PPS: [UInt8] = [0x68, 0xCE, 0x38, 0x80]
		let IDR: [UInt8] = [0x65] + [UInt8](repeating: 0x33, count: 300)
		let stream: Data = annexBStream(of: [SPS, PPS, IDR], startCodeLengths: startCodeLengths)
		let buffers: [CMSampleBuffer] = await deliveredBuffers(for: stream)
		try #require(buffers.count == 1)
		#expect(try bytes(of: buffers[0]) == lengthPrefixed(IDR))
		#expect(try parameterSet(at: 0, of: buffers[0]) == SPS)
		#expect(try parameterSet(at: 1, of: buffers[0]) == PPS)
	}

	/// 只含一個 NAL 的切片，輸出要與餵入獨立的 `Data` 相同。
	@Test(arguments: [3, 4], [1, 100])
	func `single nal in data slice is delivered intact`(startCodeLength: Int, offset: Int) async throws {
		let NAL: [UInt8] = sliceNAL(filledWith: 0x44, payloadCount: 32)
		let stream: Data = annexBStream(of: [NAL], startCodeLengths: [startCodeLength])
		let buffers: [CMSampleBuffer] = await deliveredBuffers(for: slice(of: stream, offset: offset))
		try #require(buffers.count == 1)
		#expect(try bytes(of: buffers[0]) == lengthPrefixed(NAL))
	}

	/// 含多個 NAL 的切片要逐包切開，參數集與影格內容各自等於餵入的 NAL。
	@Test(arguments: [[4, 4, 4], [3, 3, 3], [4, 3, 4]], [1, 100])
	func `multiple nals in data slice are split intact`(startCodeLengths: [Int], offset: Int) async throws {
		let SPS: [UInt8] = [0x67, 0x42, 0x00, 0x0A, 0xF8, 0x41, 0xA2]
		let PPS: [UInt8] = [0x68, 0xCE, 0x38, 0x80]
		let IDR: [UInt8] = [0x65] + [UInt8](repeating: 0x55, count: 32)
		let stream: Data = annexBStream(of: [SPS, PPS, IDR], startCodeLengths: startCodeLengths)
		let buffers: [CMSampleBuffer] = await deliveredBuffers(for: slice(of: stream, offset: offset))
		try #require(buffers.count == 1)
		#expect(try bytes(of: buffers[0]) == lengthPrefixed(IDR))
		#expect(try parameterSet(at: 0, of: buffers[0]) == SPS)
		#expect(try parameterSet(at: 1, of: buffers[0]) == PPS)
	}

	/// 只有 3 位元組起始碼、後面沒有內容的資料不構成封包，需安全忽略。
	@Test
	func `short start code without content is a no-op`() async {
		let buffers: [CMSampleBuffer] = await deliveredBuffers(for: Data([0x00, 0x00, 0x01]))
		#expect(buffers.isEmpty)
	}
}

#endif
