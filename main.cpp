/**
 * Copyright (C) 2018 Dean De Leo, email: dleo[at]cwi.nl
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 *
 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License
 * along with this program.  If not, see <https://www.gnu.org/licenses/>.
 */

#include <iostream>

#include "configuration.hpp"
#include "database.hpp"
#include "errorhandling.hpp"
#include "distribution/driver.hpp"
#include "pma/driver.hpp"

using namespace std;

int main(int argc, char* argv[]){
    try {
        // initialise the available data structures and experiments that can be executed
        pma::initialise();

        // initialise the distributions
        distribution::initialise();

        // parse the command line and retrieve the user arguments
        config().parse_command_line_args(argc, argv);

        // manipulate the user arguments before storing into the database, possibly perform some sanity checks
        pma::prepare_parameters();

        // store the current settings, environment & parameters into a SQLite database
        config().initialise_database();

        // create the required data structure & fire the experiment
        pma::execute();

        cout << "Done\n" << endl;
    } catch (const Exception& e){
        cerr << "Kind: " << e.getExceptionClass() << ", file: " << e.getFile() << ", function: " << e.getFunction() << ", line: " << e.getLine() << "\n";
        cerr << "ERROR: " << e.what() << "\n";
        // 必须返回非 0:否则任何脚本(基线采集、OpenEvolve 的 evaluator、CI)都
        // 无法区分"跑成功了"和"抛异常了"。range_query 的 SANITY CHECK 失败正是
        // 走这条路径 —— 原先返回 0 会让正确性闸门形同虚设。见 evolve/HANDOFF.md。
        return 1;
    } catch (const std::exception& e){
        cerr << "ERROR (std::exception): " << e.what() << "\n";
        return 1;
    } catch (...){
        cerr << "ERROR: unknown exception\n";
        return 1;
    }

    return 0;
}
