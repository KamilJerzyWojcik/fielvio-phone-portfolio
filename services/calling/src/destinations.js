import { parsePhoneNumberFromString } from 'libphonenumber-js/max';

// ISO 3166-1 codes for the 27 EU member states.
export const EU_COUNTRIES = Object.freeze([
  'AT', 'BE', 'BG', 'HR', 'CY', 'CZ', 'DK', 'EE', 'FI', 'FR', 'DE', 'GR', 'HU',
  'IE', 'IT', 'LV', 'LT', 'LU', 'MT', 'NL', 'PL', 'PT', 'RO', 'SK', 'SI', 'ES', 'SE'
]);

// Åland uses Finland's country calling code and is part of the EU.
const euNumberingRegions = new Set([...EU_COUNTRIES, 'AX']);

export function allowsDestination(config, number) {
  if (config.destinationPolicy !== 'eu') return config.allowedNumbers.has(number);
  const parsed = parsePhoneNumberFromString(number, { extract: false });
  return euNumberingRegions.has(parsed?.country) && parsed.number === number && parsed.isValid();
}
