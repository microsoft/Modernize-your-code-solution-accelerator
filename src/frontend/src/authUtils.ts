import { headerBuilder } from "./api/config";

export async function GetAuthDetails() {
    return headerBuilder({ 'Content-Type': 'application/json' });
  }
  