#include "miniz.h"

#include <stdint.h>
#include <stdlib.h>

typedef struct {
    mz_zip_archive archive;
} KecoMinizArchive;

typedef struct {
    uint16_t version_made_by;
    uint16_t bit_flag;
    uint16_t method;
    uint32_t external_attributes;
    uint64_t compressed_bytes;
    uint64_t uncompressed_bytes;
    int32_t is_directory;
    int32_t is_encrypted;
    int32_t is_supported;
} KecoMinizStat;

void *keco_miniz_reader_open(const void *bytes, size_t length) {
    KecoMinizArchive *handle = (KecoMinizArchive *)calloc(1, sizeof(*handle));
    if (!handle) return NULL;
    if (!mz_zip_reader_init_mem(&handle->archive, bytes, length, 0)) {
        free(handle);
        return NULL;
    }
    return handle;
}

void keco_miniz_reader_close(void *opaque) {
    KecoMinizArchive *handle = (KecoMinizArchive *)opaque;
    if (!handle) return;
    mz_zip_reader_end(&handle->archive);
    free(handle);
}

uint32_t keco_miniz_reader_file_count(void *opaque) {
    KecoMinizArchive *handle = (KecoMinizArchive *)opaque;
    return mz_zip_reader_get_num_files(&handle->archive);
}

int32_t keco_miniz_reader_is_zip64(void *opaque) {
    KecoMinizArchive *handle = (KecoMinizArchive *)opaque;
    return mz_zip_is_zip64(&handle->archive) ? 1 : 0;
}

int32_t keco_miniz_reader_stat(void *opaque, uint32_t index, KecoMinizStat *output) {
    KecoMinizArchive *handle = (KecoMinizArchive *)opaque;
    mz_zip_archive_file_stat stat;
    if (!mz_zip_reader_file_stat(&handle->archive, index, &stat)) return 0;
    output->version_made_by = stat.m_version_made_by;
    output->bit_flag = stat.m_bit_flag;
    output->method = stat.m_method;
    output->external_attributes = stat.m_external_attr;
    output->compressed_bytes = stat.m_comp_size;
    output->uncompressed_bytes = stat.m_uncomp_size;
    output->is_directory = stat.m_is_directory;
    output->is_encrypted = stat.m_is_encrypted;
    output->is_supported = stat.m_is_supported;
    return 1;
}

size_t keco_miniz_reader_filename(void *opaque, uint32_t index, char *buffer, size_t buffer_length) {
    KecoMinizArchive *handle = (KecoMinizArchive *)opaque;
    return mz_zip_reader_get_filename(&handle->archive, index, buffer, (mz_uint)buffer_length);
}

int32_t keco_miniz_reader_extract(void *opaque, uint32_t index, void *buffer, size_t buffer_length) {
    KecoMinizArchive *handle = (KecoMinizArchive *)opaque;
    return mz_zip_reader_extract_to_mem(&handle->archive, index, buffer, buffer_length, 0) ? 1 : 0;
}

#ifdef KECO_MINIZ_TEST_WRITER
void *keco_miniz_writer_open(void) {
    KecoMinizArchive *handle = (KecoMinizArchive *)calloc(1, sizeof(*handle));
    if (!handle) return NULL;
    if (!mz_zip_writer_init_heap(&handle->archive, 0, 1024)) {
        free(handle);
        return NULL;
    }
    return handle;
}

void *keco_miniz_writer_open_zip64(void) {
    KecoMinizArchive *handle = (KecoMinizArchive *)calloc(1, sizeof(*handle));
    if (!handle) return NULL;
    if (!mz_zip_writer_init_heap_v2(&handle->archive, 0, 1024, MZ_ZIP_FLAG_WRITE_ZIP64)) {
        free(handle);
        return NULL;
    }
    return handle;
}

int32_t keco_miniz_writer_add(void *opaque, const char *name, const void *body, size_t body_length) {
    KecoMinizArchive *handle = (KecoMinizArchive *)opaque;
    return mz_zip_writer_add_mem(&handle->archive, name, body, body_length, MZ_BEST_COMPRESSION) ? 1 : 0;
}

int32_t keco_miniz_writer_add_claimed(void *opaque, const char *name, uint64_t uncompressed_length) {
    KecoMinizArchive *handle = (KecoMinizArchive *)opaque;
    static const unsigned char empty_deflate[] = { 0x03, 0x00 };
    return mz_zip_writer_add_mem_ex(&handle->archive, name, empty_deflate, sizeof(empty_deflate), NULL, 0,
                                    MZ_BEST_COMPRESSION | MZ_ZIP_FLAG_COMPRESSED_DATA,
                                    uncompressed_length, 0) ? 1 : 0;
}

int32_t keco_miniz_writer_finalize(void *opaque, void **output, size_t *output_length) {
    KecoMinizArchive *handle = (KecoMinizArchive *)opaque;
    return mz_zip_writer_finalize_heap_archive(&handle->archive, output, output_length) ? 1 : 0;
}

void keco_miniz_writer_close(void *opaque) {
    KecoMinizArchive *handle = (KecoMinizArchive *)opaque;
    if (!handle) return;
    mz_zip_writer_end(&handle->archive);
    free(handle);
}

void keco_miniz_free(void *memory) {
    mz_free(memory);
}
#endif
