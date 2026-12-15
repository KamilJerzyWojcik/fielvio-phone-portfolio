import test from 'node:test';
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';
import { getExampleNumber } from 'libphonenumber-js/max';
import { allowsDestination, EU_COUNTRIES } from '../src/destinations.js';

const mobileExamples = createRequire(import.meta.url)('libphonenumber-js/examples.mobile.json');
const policy = { destinationPolicy: 'eu', allowedNumbers: new Set() };

test('EU policy covers all member numbering plans and excludes nearby non-members', () => {
  assert.equal(new Set(EU_COUNTRIES).size, 27);
  for (const country of [...EU_COUNTRIES, 'AX']) {
    assert.equal(allowsDestination(policy, getExampleNumber(country, mobileExamples).number), true, country);
  }
  for (const country of ['AD', 'CH', 'GB', 'MC', 'NO', 'SM', 'UA', 'US']) {
    assert.equal(allowsDestination(policy, getExampleNumber(country, mobileExamples).number), false, country);
  }
  assert.equal(allowsDestination(policy, '+390669812345'), false, 'Vatican fixed line shares +39');
  assert.equal(allowsDestination(policy, '+3461'), false, 'incomplete Spanish number');
  assert.equal(allowsDestination(policy, '+80012345678'), false, 'global service');
});
