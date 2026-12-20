from uuid import UUID

from sqlalchemy import update
from sqlalchemy.orm import Session

from .database import Article, MarkAllReadOperation
from .errors import APIProblem
from .schemas import MarkAllReadResult
from .work_queue import insert_for


def mark_all_read(db: Session, operation_id: UUID) -> MarkAllReadResult:
    key = str(operation_id)
    claimed = db.scalar(
        insert_for(db, MarkAllReadOperation)
        .values(operation_id=key, updated_count=0)
        .on_conflict_do_nothing(index_elements=[MarkAllReadOperation.operation_id])
        .returning(MarkAllReadOperation.operation_id)
    )
    if claimed is None:
        return read_receipt(db, operation_id)

    # The UPDATE's statement snapshot is the operation boundary.
    changed = db.execute(
        update(Article).where(Article.is_read.is_(False)).values(is_read=True)
    ).rowcount
    db.execute(
        update(MarkAllReadOperation)
        .where(MarkAllReadOperation.operation_id == key)
        .values(updated_count=changed)
    )
    db.commit()
    return MarkAllReadResult(operation_id=operation_id, updated_count=changed)


def read_receipt(db: Session, operation_id: UUID) -> MarkAllReadResult:
    receipt = db.get(MarkAllReadOperation, str(operation_id))
    if receipt is None:
        raise APIProblem("read_operation_not_found", "尚未记录这次一键已阅。", 404)
    return MarkAllReadResult(operation_id=operation_id, updated_count=receipt.updated_count)
