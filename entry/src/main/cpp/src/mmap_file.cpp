#include "mmap_file.h"

#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>
#include <cerrno>

#define LOG_TAG "[TimbravaNative][Mmap]"
#include <hilog/log.h>

namespace timbrava {

MmapFile::~MmapFile()
{
    close();
}

bool MmapFile::open(int fd)
{
    close();
    if (fd < 0) {
        return false;
    }
    // fstat 取尺寸:lseek(END) 会移动 dup 共享的文件偏移,后续 FILE* 头解析会读到 EOF(DSD 回归实证)
    struct stat st {};
    if (::fstat(fd, &st) != 0 || st.st_size <= 0 || static_cast<size_t>(st.st_size) < kMinMmapSize) {
        return false;
    }
    void *p = ::mmap(nullptr, static_cast<size_t>(st.st_size), PROT_READ, MAP_PRIVATE, fd, 0);
    if (p == MAP_FAILED) {
        OH_LOG_Print(LOG_APP, LOG_INFO, 0, LOG_TAG, "mmap fail errno=%{public}d size=%{public}lld",
                     errno, static_cast<long long>(st.st_size));
        return false;
    }
    const size_t mapSize = static_cast<size_t>(st.st_size);
    // 顺序流式提示 + 仅预读前 512KB,避免 1GB+ DSD/FLAC 整文件 WILLNEED 引发内存暴涨与打开卡顿
    ::madvise(p, mapSize, MADV_SEQUENTIAL);
    const size_t preload = mapSize < (512u * 1024u) ? mapSize : (512u * 1024u);
    ::madvise(p, preload, MADV_WILLNEED);
    data_ = static_cast<uint8_t *>(p);
    size_ = mapSize;
    OH_LOG_Print(LOG_APP, LOG_INFO, 0, LOG_TAG, "mmap ok size=%{public}lld",
                 static_cast<long long>(size_));
    return true;
}

void MmapFile::close()
{
    if (data_ != nullptr) {
        ::munmap(data_, size_);
        data_ = nullptr;
        size_ = 0;
    }
}

} // namespace timbrava
