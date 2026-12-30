// 无锁 SPSC 环形字节缓冲:解码线程单写,渲染回调单读。
// 读侧完全无锁(wait-free,零 mutex/cv/syscall,适配 OHAudio 实时渲染回调);
// 写侧满时短睡背压(条件变量仅用于写侧与 abort/setWritable 控制唤醒,读侧绝不触碰)。
#ifndef TIMBRAVA_RING_BUFFER_H
#define TIMBRAVA_RING_BUFFER_H

#include <algorithm>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <cstring>
#include <mutex>
#include <vector>

namespace timbrava {

class RingBuffer {
public:
    explicit RingBuffer(size_t capacity) : cap_(roundUpPow2(capacity)), buf_(cap_) {}

    // 阻塞写(解码/预热线程):直到 len 全部写入或 abort/不可写。返回实际写入字节数。
    size_t write(const uint8_t *data, size_t len) {
        if (data == nullptr || len == 0) {
            return 0;
        }
        size_t written = 0;
        const size_t mask = cap_ - 1;
        while (written < len) {
            if (aborted_.load(std::memory_order_acquire) || !writable_.load(std::memory_order_acquire)) {
                break;
            }
            const uint64_t r = readPos_.load(std::memory_order_acquire);
            const uint64_t w = writePos_.load(std::memory_order_relaxed);
            const uint64_t free = static_cast<uint64_t>(cap_) - (w - r);
            if (free == 0) {
                std::unique_lock<std::mutex> lk(waitM_);
                waitCv_.wait_for(lk, std::chrono::milliseconds(2), [this]() {
                    if (aborted_.load(std::memory_order_acquire) || !writable_.load(std::memory_order_acquire)) {
                        return true;
                    }
                    const uint64_t cr = readPos_.load(std::memory_order_acquire);
                    const uint64_t cw = writePos_.load(std::memory_order_relaxed);
                    return (static_cast<uint64_t>(cap_) - (cw - cr)) > 0;
                });
                continue;
            }
            const size_t n = static_cast<size_t>(std::min<uint64_t>(len - written, free));
            const size_t tail = static_cast<size_t>(w) & mask;
            const size_t first = std::min(n, cap_ - tail);
            std::memcpy(buf_.data() + tail, data + written, first);
            if (n > first) {
                std::memcpy(buf_.data(), data + written + first, n - first);
            }
            writePos_.store(w + n, std::memory_order_release);
            written += n;
        }
        return written;
    }

    // 非阻塞无锁读(实时渲染回调线程):零 mutex / 零 syscall / 零内存分配。
    size_t read(uint8_t *out, size_t len) noexcept {
        if (out == nullptr || len == 0) {
            return 0;
        }
        const uint64_t r = readPos_.load(std::memory_order_relaxed);
        const uint64_t w = writePos_.load(std::memory_order_acquire);
        const uint64_t avail = w - r;
        if (avail == 0) {
            return 0;
        }
        const size_t n = static_cast<size_t>(std::min<uint64_t>(len, avail));
        const size_t mask = cap_ - 1;
        const size_t head = static_cast<size_t>(r) & mask;
        const size_t first = std::min(n, cap_ - head);
        std::memcpy(out, buf_.data() + head, first);
        if (n > first) {
            std::memcpy(out + first, buf_.data(), n - first);
        }
        readPos_.store(r + n, std::memory_order_release);
        return n;
    }

    // 清空缓冲:调用方必须保证读写双方均已静默(seek/stop 或已等待渲染回调退出当前帧)。
    void flushAll() {
        readPos_.store(0, std::memory_order_release);
        writePos_.store(0, std::memory_order_release);
        notifyWaiter();
    }

    size_t capacity() const noexcept { return cap_; }

    void abort() {
        aborted_.store(true, std::memory_order_release);
        notifyWaiter();
    }

    void reset() {
        aborted_.store(false, std::memory_order_release);
        writable_.store(true, std::memory_order_release);
        readPos_.store(0, std::memory_order_release);
        writePos_.store(0, std::memory_order_release);
        notifyWaiter();
    }

    // 解码线程在 pause / 停止时挂起写入
    void setWritable(bool w) {
        writable_.store(w, std::memory_order_release);
        notifyWaiter();
    }

    // 当前可读字节数(无锁精确快照)
    size_t sizeLocked() const noexcept {
        const uint64_t w = writePos_.load(std::memory_order_acquire);
        const uint64_t r = readPos_.load(std::memory_order_acquire);
        return w >= r ? static_cast<size_t>(w - r) : 0;
    }

    void waitDrainedOrSpace(int timeoutMs) {
        std::unique_lock<std::mutex> lk(waitM_);
        waitCv_.wait_for(lk, std::chrono::milliseconds(timeoutMs));
    }

private:
    static size_t roundUpPow2(size_t n) noexcept {
        if (n < 4096) {
            return 4096;
        }
        size_t p = 1;
        while (p < n && p <= (SIZE_MAX >> 1)) {
            p <<= 1;
        }
        return p;
    }

    void notifyWaiter() {
        {
            std::lock_guard<std::mutex> lk(waitM_);
        }
        waitCv_.notify_all();
    }

    size_t cap_;
    std::vector<uint8_t> buf_;
    alignas(64) std::atomic<uint64_t> readPos_{0};
    alignas(64) std::atomic<uint64_t> writePos_{0};
    std::atomic<bool> aborted_{false};
    std::atomic<bool> writable_{true};
    std::mutex waitM_;
    std::condition_variable waitCv_;
};

} // namespace timbrava

#endif
