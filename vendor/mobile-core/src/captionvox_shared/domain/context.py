"""Canonical Python contract for the context passed to transcription text tasks."""


def validate_optional_context(value):
    """An explicit null means no topic; present profiles retain strict validation."""
    return None if value is None else validate_context(value)


def validate_context(value):
    if not isinstance(value, dict):
        raise ValueError('Context is required')
    result = {}
    for name, maximum in (('name',120),('description',900)):
        item=value.get(name)
        if not isinstance(item,str) or not item.strip() or len(item)>maximum:
            raise ValueError(f'Invalid context {name} (limit {maximum})')
        result[name]=item
    glossary=value.get('glossary',[])
    if not isinstance(glossary,list) or len(glossary)>20 or any(
            not isinstance(term,str) or not term.strip() or len(term)>60 for term in glossary):
        raise ValueError('Invalid glossary: maximum 20 terms of 60 characters')
    result['glossary']=list(glossary)
    if 'id' in value:
        if not isinstance(value['id'],str) or not value['id'].strip() or len(value['id'])>100:
            raise ValueError('Invalid context ID')
        result['id']=value['id']
    return result
