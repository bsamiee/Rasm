# Workbook test vectors

These are independent, pre-existing workbook files, rather than files written by the code under test.

| [INDEX] | [FIXTURE]                                 | [PROVENANCE]                                                                                                                                                                                                                                     | [ORACLE]                                                                                                                                                                                                                                                                                         |
| :-----: | :---------------------------------------- | :----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | :----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
|  [01]   | `date.xls`, `date.xlsb`, `date.ods`       | [Calamine, commit 9a0d474ac4, tests/](https://github.com/tafia/calamine/tree/9a0d474ac443a50124a7690ed3c886014fbb61fe/tests) (MIT)                                                                                                               | [Upstream assertions](https://github.com/tafia/calamine/blob/9a0d474ac443a50124a7690ed3c886014fbb61fe/tests/test.rs): A1 is 2021-01-01; A3 is the documented elapsed time                                                                                                                        |
|  [02]   | `excel97_password.xls`, `excel97_xor.xls` | [msoffice-crypto, commit 76fb5a5b43, tests/fixtures/](https://github.com/Slurp9187/msoffice-crypto/tree/76fb5a5b43351d1e4dea3723c722fb8650fd81be/tests/fixtures) (Apache-2.0 or MIT; upstream notes generated program output carries no license) | [Independent Excel COM checks](https://github.com/Slurp9187/msoffice-crypto/blob/76fb5a5b43351d1e4dea3723c722fb8650fd81be/tools/office_com_check_binary.ps1), password `testpass`: the RC4 file carries the Excel 97 fixture sentence, and the XOR file carries the unencrypted fixture sentence |

MIT license notices for the sources follow.

The MIT License (MIT)

Copyright (c) 2016 Johann Tuffe

Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT.  IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.

MIT License

Copyright (c) 2026 Slurp9187

Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
